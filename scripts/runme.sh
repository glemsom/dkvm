#!/bin/sh
# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ FILE:  runme.sh
# ║
# ║ USAGE: runme.sh INSTALL_DISK
# ║
# ║ DKVM installation script for setting up Alpine Linux with
# ║ KVM virtualization support, GPU passthrough, and VFIO.
# ╚═══════════════════════════════════════════════════════════════════════════════════╝

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ NAME: err
# ║ Display error message and spawn recovery shell
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
err() {
	echo "ERROR" "$@"
	/bin/sh
}

if [ -z "$1" ]; then
	echo "Please use $0 INSTALL_DISK."
	echo "For example $0 /dev/sda"
	exit 1
else
	if [ -e "$1" ]; then
		installDisk="$1"
	else
		echo "Error, $1 does not exist"
		exit 1
	fi
fi

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Create bootable partition on target disk
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "Creating partition-table"
echo "
n
p
1


t
c
p
a
1
w
" | fdisk "$installDisk"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Format the newly created partition as FAT32
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
modprobe vfat
echo "Formatting usb disk"
mkfs.vfat -n dkvm "${installDisk}1"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Mount the USB disk for installation
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
mkdir -p /media/usb
mount "${installDisk}1" /media/usb || err "Cannot mount ${installDisk}1 to /media/usb"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Run Alpine Linux setup using answer file from ISO
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
setup-alpine -e -f /media/cdrom/answer.txt

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Make the USB disk bootable using Alpine ISO
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
setup-bootable /media/sr0 "${installDisk}1"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Setup persistent APK cache on USB for offline package management
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "Creating persistent apk cache"
mkdir -p /media/usb/cache || err "Cannot create cache folder"
if [ ! -L /etc/apk/cache ]; then
	ln -s /media/usb/cache /etc/apk/cache || err "Cannot create apk cache symink"
fi

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Enable community repositories and install DKVM required packages
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "Enable extra repositories"
sed -i '/^#.*v3.*community/s/^#/@community /' /etc/apk/repositories

# Add DKVM-QEMU repository
echo "Adding DKVM-QEMU repository"
wget -O /etc/apk/keys/signkey.rsa.pub https://raw.githubusercontent.com/glemsom/dkvm-qemu/main/keys/signkey.rsa.pub
echo "@dkvm https://glemsom.github.io/dkvm-qemu/" >>/etc/apk/repositories

apk update
apk upgrade
apk add ca-certificates wget util-linux bridge bridge-utils amd-ucode intel-ucode qemu-img@dkvm qemu-hw-usb-host@dkvm qemu-system-x86_64@dkvm ovmf@community qemu-hw-display-virtio-vga@dkvm swtpm@community bash dialog bc nettle jq lvm2 e2fsprogs pciutils irqbalance hwloc-tools capstone@community libslirp@community vde2-libs@community || err "Cannot install packages"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure GRUB with IOMMU and VFIO kernel parameters for DKVM
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
extraArgs="mitigations=off intel_iommu=on amd_iommu=on iommu=pt elevator=noop waitusb=5 blacklist=amdgpu split_lock_detect=off"
[ -e /media/usb/boot/grub/grub.cfg.old ] && rm -f /media/usb/boot/grub/grub.cfg.old
cp /media/usb/boot/grub/grub.cfg /media/usb/boot/grub/grub.cfg.old
cat /media/usb/boot/grub/grub.cfg.old | sed 's/^menuentry .*{/menuentry "DKVM" {/g' | sed "/^linux/ s/$/ $extraArgs /" | sed 's/quiet//g' | sed 's/\(modules=[^ ]*\)/\1,vfio-pci/' | sed 's#initrd.*/boot/initramfs-lts#initrd /boot/amd-ucode.img /boot/intel-ucode.img /boot/initramfs-lts#' >/media/usb/boot/grub/grub.cfg || err "Cannot patch grub"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Copy CPU microcode updates to boot partition
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
cp /boot/amd-ucode.img /media/usb/boot/ || echo "amd-ucode.img not found"
cp /boot/intel-ucode.img /media/usb/boot/ || echo "intel-ucode.img not found"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Update to latest LTS kernel in repository
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
update-kernel -v /media/usb/boot/

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure system services and network for DKVM
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
rc-update add lvm default
rc-update add local default
rc-update add ntpd default

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Enable root SSH login
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
sed -i 's/#PermitRootLogin.*/PermitRootLogin yes/g' /etc/ssh/sshd_config

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure QEMU bridge helper permissions
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "allow br0" >/etc/qemu/bridge.conf
echo "set bell-style none" >>/etc/inputrc

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Load KVM and VFIO kernel modules for virtualization
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "
kvm_intel
kvm_amd
vfio_iommu_type1
tun
vfio-pci
vfio" >>/etc/modules

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure VFIO and KVM module parameters
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo "options kvm-intel nested=1 enable_apicv=1
options kvm-amd nested=1 avic=1
options kvm ignore_msrs=1
blacklist snd_hda_intel
blacklist amdgpu
" >/etc/modprobe.d/vfio.conf

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Create local script to mount DKVM data folder from fstab
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
echo '#!/bin/sh
# Mount DKVM data folder from fstab
mkdir /media/dkvmdata
mount -a
' >>/etc/local.d/dkvm_folder.start
chmod +x /etc/local.d/dkvm_folder.start

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure one-shot IRQ balancing at boot
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
cat >/etc/local.d/irqbalance.start <<'EOF'
#!/bin/sh
# Balance IRQs once at boot, only when CPUs are isolated for guests.
# irqbalance reads /sys/devices/system/cpu/isolated and nohz_full itself.
if grep -qE '(^|[[:space:]])isolcpus=' /proc/cmdline 2>/dev/null; then
	exec /usr/sbin/irqbalance --oneshot
fi
EOF
chmod +x /etc/local.d/irqbalance.start

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Install DKVM Manager and configure TTY1
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
if [ -f /media/cdrom/dkvmmanager ]; then
	echo "Installing DKVM Manager..."
	cp /media/cdrom/dkvmmanager /usr/bin/dkvmmanager
	chmod +x /usr/bin/dkvmmanager
	lbu include /usr/bin/dkvmmanager
	echo "Configuring DKVM Manager on tty1..."
	if grep -q '^tty1::' /etc/inittab; then
		sed -i 's#^tty1::.*#tty1::respawn:/usr/bin/dkvmmanager#' /etc/inittab
	else
		echo 'tty1::respawn:/usr/bin/dkvmmanager' >>/etc/inittab
	fi
	lbu include /etc/inittab
	echo "DKVM Manager installed and configured on tty1."
else
	err "DKVM Manager binary not found on CD-ROM"
fi

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Finalize installation with APK cache and local backup
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
setup-apkcache /media/usb/cache
setup-lbu usb

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Update fstab with DKVM mount points
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
cat >/etc/fstab <<EOF
/dev/cdrom	/media/cdrom	iso9660	noauto,ro 0 0
LABEL=dkvm     /media/usb    vfat   noauto,ro 0 0
LABEL=dkvmdata /media/dkvmdata  ext4 defaults,discard,nofail 0 0
EOF

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Configure LVM discards and ACPI power button handling
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
sed 's/# issue_discards.*/issue_discards = 1/' -i /etc/lvm/lvm.conf
printf 'echo -e \x27{ "execute": "qmp_capabilities" }\\n{ "execute": "system_powerdown" }\x27 | timeout 5 nc localhost 4444' >/etc/acpi/PWRF/00000080

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ Clean up APK cache and zero-fill free space
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
rm -rf /media/usb/cache/linux-*
for c in $(seq 1 10); do dd if=/dev/zero of=/media/usb/cache/linux-zero-fill bs=1M count=1024; done
rm -f /media/usb/cache/linux-zero-fill

apk cache -v sync
lbu commit -d -v

sync
sleep 2
echo "INSTALLATION COMPLETED"
poweroff
