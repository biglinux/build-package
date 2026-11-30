#!/usr/bin/env bash
# Signs the packages of a biglinux/big-kernel build for Secure Boot, after the
# build and outside it: the build container never holds the key.
#
#   secureboot-sign.sh KEY SIGNING_CRT CA_CRT PACKAGE...
#
# KEY is the signing key, SIGNING_CRT its certificate, issued by CA_CRT, the
# certificate users enroll as their MOK. Each package is unpacked, signed and
# packed again in place, in makepkg's layout:
#   - EFI binaries shim starts, with the signing key, so shim follows the
#     certificate up to the enrolled CA: the kernel image
#     (usr/lib/modules/*/vmlinuz) and the GRUB of big-secureboot;
#   - every kernel module not signed by the kernel's own build-time key
#     (the out-of-tree drivers), which the kernel checks against the signing
#     certificate built into it.
# Every signature is checked after it is made, and a package that should carry
# one and does not stops the run: nothing unsigned reaches the publisher.
#
# Runs as root, so the files keep the owners makepkg gave them. The package
# comes from a build that runs code from outside, and root follows a link
# wherever it points: every file is read and written as a plain file reached
# without one, and signed as a copy put back by rename.

set -Eeuo pipefail

die() {
    printf 'secureboot-sign: %s\n' "$*" >&2
    exit 1
}

(($# >= 4)) || die 'usage: secureboot-sign.sh KEY SIGNING_CRT CA_CRT PACKAGE...'
key=$1 crt=$2 ca=$3
shift 3
((EUID == 0)) || die 'run it as root, so the packages keep their owners'
for tool in sbsign sbverify sbattach openssl bsdtar zstd xz gzip modinfo; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
done
[[ $(openssl pkey -in "$key" -pubout) == "$(openssl x509 -in "$crt" -noout -pubkey)" ]] ||
    die "the key does not belong to $crt"
openssl verify -CAfile "$ca" "$crt" >/dev/null || die "$crt is not issued by $ca"

# What the kernel and kmod report for a module signed with the key: the
# issuer and serial number the signature names.
ca_name=$(openssl x509 -in "$ca" -noout -subject -nameopt multiline | sed -n 's/^ *commonName *= //p')
serial=$(openssl x509 -in "$crt" -noout -serial)
serial=${serial#serial=}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
work=$(realpath "$work")

# A path the package does not redirect: no link along it.
physical() {
    [[ $(realpath -e -- "$1" 2>/dev/null) == "$1" ]]
}

# Puts the signed copy at the package's path with the original's owner and
# mode.
put_back() {
    chown --reference="$2" "$1"
    chmod --reference="$2" "$1"
    mv -f "$1" "$2"
}

sign_efi() {
    local image=$1 copy=$work/image.efi
    cp "$image" "$copy"
    # A signature already there would stay beside ours.
    while [[ $(sbverify --list "$copy" 2>/dev/null) == *'signature 1'* ]]; do
        sbattach --remove "$copy" >/dev/null
    done
    sbsign --key "$key" --cert "$crt" --output "$copy.signed" "$copy" >/dev/null
    sbverify --cert "$crt" "$copy.signed" >/dev/null || die "${image#"$root"/} does not verify"
    put_back "$copy.signed" "$image"
    rm -f "$copy"
    printf '  signed %s\n' "${image#"$root"/}"
}

# Drops the signatures appended to a module: DKMS signs what it builds with a
# throwaway key of its own.
strip_module_signature() {
    local module=$1 size siglen
    local marker='~Module signature appended~'
    while size=$(stat -c %s "$module") && ((size > 40)) &&
        tail -c 28 "$module" | cmp -s - <(printf '%s\n' "$marker"); do
        # struct module_signature: 8 bytes, then the signature length as a
        # big-endian 32-bit number, then the marker.
        siglen=$(od -An -tu1 -j $((size - 32)) -N4 "$module" |
            awk '{ print (($1 * 256 + $2) * 256 + $3) * 256 + $4 }')
        truncate -s $((size - 28 - 12 - siglen)) "$module"
    done
}

# The kernel's module signature: a detached PKCS#7 without certificates, as
# scripts/sign-file makes it, then struct module_signature (id_type 2,
# PKCS#7) and the marker.
sign_module() {
    local module=$1 plain=$work/module.ko compressor siglen shift
    case $module in
    *.ko.zst) compressor=zstd ;;
    *.ko.xz) compressor=xz ;;
    *.ko.gz) compressor=gzip ;;
    *) compressor= ;;
    esac
    if [[ -n $compressor ]]; then
        "$compressor" -dc "$module" >"$plain"
    else
        cp "$module" "$plain"
    fi
    strip_module_signature "$plain"
    openssl cms -sign -binary -noattr -nocerts -nosmimecap -md sha512 \
        -signer "$crt" -inkey "$key" -in "$plain" -outform DER -out "$plain.p7s"
    siglen=$(stat -c %s "$plain.p7s")
    {
        cat "$plain.p7s"
        printf '\0\0\002\0\0\0\0\0'
        for shift in 24 16 8 0; do
            printf '%b' "\\0$(printf %03o $((siglen >> shift & 255)))"
        done
        printf '~Module signature appended~\n'
    } >>"$plain"
    rm -f "$plain.p7s"
    [[ $(modinfo -F signer "$plain") == "$ca_name" && $(modinfo -F sig_key "$plain" | tr -d ':') == "$serial" ]] ||
        die "${module#"$root"/} does not carry the signing key's signature"
    case $compressor in
    zstd) zstd -qc -19 "$plain" >"$work/signed.ko" ;;
    xz) xz -qc --check=crc32 --lzma2=dict=1MiB "$plain" >"$work/signed.ko" ;;
    gzip) gzip -qcn -9 "$plain" >"$work/signed.ko" ;;
    *) cp "$plain" "$work/signed.ko" ;;
    esac
    rm -f "$plain"
    put_back "$work/signed.ko" "$module"
}

# makepkg's package layout: .MTREE first, then the metadata, then the files.
# The size is makepkg's: the bytes of the files, each hard link once.
repack() {
    local package=$1 size
    cd "$root"
    size=$(find . -type f ! -path ./.MTREE ! -path ./.PKGINFO ! -path ./.BUILDINFO \
        ! -path ./.INSTALL ! -path ./.CHANGELOG -printf '%i %s\n' |
        awk '!seen[$1]++ { total += $2 } END { print total + 0 }')
    sed -i "s/^size = .*/size = $size/" .PKGINFO
    find . -mindepth 1 -printf '%P\0' | LC_ALL=C sort -z | grep -zv '^\.MTREE$' >"$work/files"
    LANG=C bsdtar -cnf - --format=mtree \
        --options='!all,use-set,type,uid,gid,mode,time,size,sha256,link' \
        --null --files-from "$work/files" | gzip -c -f -n >"$work/mtree"
    put_back "$work/mtree" .MTREE
    {
        printf '.MTREE\0'
        cat "$work/files"
    } |
        LANG=C bsdtar --no-fflags --no-read-sparse --numeric-owner -cnf - --null --files-from - |
        zstd -c -T0 --ultra -20 -q >"$package.new"
    cd - >/dev/null
    mv -f "$package.new" "$package"
}

for package in "$@"; do
    [[ -f $package && ! -L $package ]] || die "$package is not a plain file"
    package=$(realpath "$package")
    root=$work/root
    rm -rf "$root"
    mkdir "$root"
    # By number: names map to the ids of this runner's users, not Arch's.
    bsdtar -xp --numeric-owner -f "$package" -C "$root"
    signed=0
    printf '%s\n' "${package##*/}"
    for meta in .PKGINFO .MTREE; do
        if [[ ! -f $root/$meta ]] || ! physical "$root/$meta"; then
            die "${package##*/} has no $meta file"
        fi
    done
    pkgname=$(sed -n 's/^pkgname = //p' "$root/.PKGINFO")
    # A kernel package always holds its image here; one that does not would
    # go out unsigned.
    if compgen -G "$root/usr/lib/modules/*/modules.builtin" >/dev/null &&
        ! compgen -G "$root/usr/lib/modules/*/vmlinuz" >/dev/null; then
        die "${package##*/} is a kernel package with no usr/lib/modules/*/vmlinuz to sign"
    fi
    # These two packages exist to carry their GRUB.
    case $pkgname in
    big-secureboot | big-secureboot-live)
        [[ -e $root/usr/share/$pkgname/grubx64.efi ]] || die "${package##*/} has no usr/share/$pkgname/grubx64.efi to sign"
        ;;
    esac
    for image in "$root"/usr/lib/modules/*/vmlinuz "$root"/usr/share/big-secureboot/grubx64.efi \
        "$root"/usr/share/big-secureboot-live/grubx64.efi; do
        [[ -e $image || -L $image ]] || continue
        if [[ ! -f $image ]] || ! physical "$image"; then
            die "${image#"$root"/} is not a plain file of the package"
        fi
        sign_efi "$image"
        signed=$((signed + 1))
    done
    if [[ -e $root/usr/lib/modules || -L $root/usr/lib/modules ]]; then
        physical "$root/usr/lib/modules" || die "${package##*/} reaches usr/lib/modules through a link"
    fi
    while IFS= read -r -d '' module; do
        # The kernel package's own modules carry the build-time key, which
        # the kernel holds; only modules built apart need the signing key.
        [[ $(modinfo -F signer "$module" 2>/dev/null) == 'Build time autogenerated kernel key' ]] && continue
        sign_module "$module"
        signed=$((signed + 1))
    done < <(find "$root/usr/lib/modules" -type f \( -name '*.ko' -o -name '*.ko.zst' -o -name '*.ko.xz' -o -name '*.ko.gz' \) -print0 2>/dev/null)
    if ((signed)); then
        repack "$package"
        printf '  %d file(s) signed\n' "$signed"
    else
        printf '  nothing to sign\n'
    fi
done
