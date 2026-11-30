#!/usr/bin/env bash
# secureboot-sign.sh signs a big-kernel package after the build: the GRUB
# image shim starts, and the modules the kernel did not sign itself, with a
# key a CA certifies. Shim and the kernel refuse anything else, and a module
# left with DKMS's throwaway signature does not load under lockdown.
# Needs openssl, sbsigntools, fakeroot, kmod, zstd and makepkg (its dirsize is
# the size oracle), and a host kernel module signed at build time to stand in
# for both kinds of module.
set -Eeuo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sign=$here/../scripts/secureboot-sign.sh

fail=0
check() { # check NAME EXPECTED ACTUAL
    if [[ $2 == "$3" ]]; then echo "ok: $1"; else
        echo "FAIL: $1: expected [$2], got [$3]"
        fail=1
    fi
}

module=$(find "/usr/lib/modules/$(uname -r)/kernel" -name '*.ko.zst' -print -quit)
efi=/usr/lib/systemd/boot/efi/systemd-bootx64.efi
[[ -n $module && -f $efi ]] || {
    echo 'skip: no host kernel module or systemd-boot image'
    exit 0
}

# A CA and a signing key it certifies, as make-keys.sh in big-kernel makes them.
cd "$work"
openssl req -new -x509 -newkey rsa:2048 -nodes -days 30 -subj '/CN=Test SB CA' \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' \
    -keyout ca.key -out ca.crt 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj '/CN=Test SB Signing' -keyout signing.key -out signing.csr 2>/dev/null
printf '%s\n' 'basicConstraints=critical,CA:FALSE' 'keyUsage=critical,digitalSignature' \
    'extendedKeyUsage=codeSigning' >ext
openssl x509 -req -in signing.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 30 \
    -extfile ext -out signing.crt 2>/dev/null
openssl req -new -x509 -newkey rsa:2048 -nodes -days 30 -subj '/CN=Other' -keyout other.key -out other.crt 2>/dev/null

# A package with a GRUB image, a module built apart (no signature) and one the
# kernel signed at build time.
root=$work/root
mkdir -p "$root/usr/share/big-secureboot" "$root/usr/lib/modules/test/extra" "$root/usr/lib/modules/test/kernel"
cp "$efi" "$root/usr/share/big-secureboot/grubx64.efi"
cp "$module" "$root/usr/lib/modules/test/kernel/builtin.ko.zst"
zstd -dqf "$module" -o "$root/usr/lib/modules/test/extra/driver.ko"
size=$(stat -c %s "$root/usr/lib/modules/test/extra/driver.ko")
siglen=$(od -An -tu1 -j $((size - 32)) -N4 "$root/usr/lib/modules/test/extra/driver.ko" |
    awk '{ print (($1 * 256 + $2) * 256 + $3) * 256 + $4 }')
truncate -s $((size - 40 - siglen)) "$root/usr/lib/modules/test/extra/driver.ko"
zstd -qf --rm "$root/usr/lib/modules/test/extra/driver.ko"
printf 'pkgname = test\npkgver = 1-1\nsize = 1\n' >"$root/.PKGINFO"
: >"$root/.MTREE"
(cd "$root" && bsdtar --zstd -cf "$work/test-1-1-x86_64.pkg.tar.zst" .MTREE .PKGINFO usr)

refused=0
fakeroot bash "$sign" other.key signing.crt ca.crt test-1-1-x86_64.pkg.tar.zst >/dev/null 2>&1 || refused=1
check 'a key that is not the certificate'"'"'s is refused' 1 "$refused"

# A kernel package whose image is not where the signer looks.
kernel=$work/kernel
mkdir -p "$kernel/usr/lib/modules/test"
: >"$kernel/usr/lib/modules/test/modules.builtin"
printf 'pkgname = kernel\npkgver = 1-1\nsize = 1\n' >"$kernel/.PKGINFO"
: >"$kernel/.MTREE"
(cd "$kernel" && bsdtar --zstd -cf "$work/kernel-1-1-x86_64.pkg.tar.zst" .MTREE .PKGINFO usr)
refused=0
fakeroot bash "$sign" signing.key signing.crt ca.crt kernel-1-1-x86_64.pkg.tar.zst >/dev/null 2>&1 || refused=1
check 'a kernel package without its image is refused' 1 "$refused"

# Packages a build could make to point the signer outside them: each is
# refused, and the files outside keep their bytes.
outside=$work/outside
mkdir -p "$outside/kernel"
cp "$efi" "$outside/kernel/vmlinuz"
printf 'untouched\n' >"$outside/file"
before=$(cat "$outside/file" "$outside/kernel/vmlinuz" | sha256sum)
hostile=$work/hostile
stage() { # stage PKGNAME: a package with a GRUB image to sign, in $hostile
    rm -rf "$hostile"
    mkdir -p "$hostile/usr/share/big-secureboot"
    cp "$efi" "$hostile/usr/share/big-secureboot/grubx64.efi"
    printf 'pkgname = %s\npkgver = 1-1\nsize = 1\n' "$1" >"$hostile/.PKGINFO"
    : >"$hostile/.MTREE"
}
refuse() { # refuse NAME: signs $hostile and expects a refusal
    local refused=0
    (cd "$hostile" && bsdtar --zstd -cf "$work/hostile-1-1-x86_64.pkg.tar.zst" .MTREE .PKGINFO usr)
    fakeroot bash "$sign" signing.key signing.crt ca.crt hostile-1-1-x86_64.pkg.tar.zst >/dev/null 2>&1 || refused=1
    check "$1 is refused" 1 "$refused"
    check "$1 leaves the files outside alone" "$before" "$(cat "$outside/file" "$outside/kernel/vmlinuz" | sha256sum)"
}
stage hostile
ln -sf "$outside/file" "$hostile/.MTREE"
refuse '.MTREE as a link'
stage hostile
ln -sf "$outside/file" "$hostile/.PKGINFO"
refuse '.PKGINFO as a link'
stage hostile
mkdir -p "$hostile/usr/lib/modules"
ln -s "$outside/kernel" "$hostile/usr/lib/modules/test"
refuse 'a kernel image behind a linked directory'
stage big-secureboot
rm "$hostile/usr/share/big-secureboot/grubx64.efi"
refuse 'big-secureboot without its GRUB'

# First signed by another key, as DKMS signs what it builds: the signer drops
# that signature before adding its own.
fakeroot bash "$sign" other.key other.crt other.crt test-1-1-x86_64.pkg.tar.zst >/dev/null
fakeroot bash "$sign" signing.key signing.crt ca.crt test-1-1-x86_64.pkg.tar.zst >/dev/null
out=$work/out
mkdir "$out"
bsdtar -xf test-1-1-x86_64.pkg.tar.zst -C "$out"
check 'GRUB verifies against the CA' 0 "$(
    sbverify --cert ca.crt "$out/usr/share/big-secureboot/grubx64.efi" >/dev/null 2>&1
    echo $?
)"
check 'the module built apart is signed by the key the CA issued' 'Test SB CA' \
    "$(modinfo -F signer "$out/usr/lib/modules/test/extra/driver.ko.zst")"
check 'the module built apart carries one signature' 1 \
    "$(zstd -dc "$out/usr/lib/modules/test/extra/driver.ko.zst" | grep -ac '~Module signature appended~')"
check 'the module the kernel signed keeps its signature' 'Build time autogenerated kernel key' \
    "$(modinfo -F signer "$out/usr/lib/modules/test/kernel/builtin.ko.zst")"
check '.MTREE lists the signed module' 1 \
    "$(zcat "$out/.MTREE" | grep -c "sha256digest=$(sha256sum "$out/usr/lib/modules/test/extra/driver.ko.zst" | cut -d' ' -f1)")"
# makepkg's own dirsize, over the files without the metadata.
files=$work/files
cp -a "$out" "$files"
rm -f "$files/.MTREE" "$files/.PKGINFO"
check '.PKGINFO size is what makepkg counts' \
    "$(cd "$files" && bash -c 'source /usr/share/makepkg/util/dirsize.sh && dirsize')" \
    "$(sed -n 's/^size = //p' "$out/.PKGINFO")"

exit "$fail"
