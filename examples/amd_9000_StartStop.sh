#!/bin/bash
# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ FILE:       amd_9000_StartStop.sh
# ║
# ║ USAGE:      amd_9000_StartStop.sh <start|stop> <PCI_ADDRESS>...
# ║             Example: amd_9000_StartStop.sh start 0000:01:00.0 0000:01:00.1
# ║
# ║ COMPATIBLE: DKVM Manager custom start/stop script
# ║
# ║ FEATURES:   • Dynamic driver detection and unbinding
# ║             • Device-specific amdgpu driver loading/unloading for VGA devices
# ║             • VFIO-PCI binding for passthrough devices
# ║             • iGPU protection setup
# ║             • One-shot IRQ rebalancing after device rebind
# ╚═══════════════════════════════════════════════════════════════════════════════════╝

set -e

if [ $# -lt 1 ]; then
	echo "Usage: $0 <start|stop> [device1] [device2] ..."
	exit 1
fi

COMMAND="$1"
shift

if [ "$COMMAND" != "start" ] && [ "$COMMAND" != "stop" ]; then
	echo "Error: First argument must be 'start' or 'stop'"
	exit 1
fi

if [ $# -eq 0 ]; then
	echo "No PCI devices provided - nothing to do"
	exit 0
fi

DEVICES="$@"

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Get the current driver for a PCI device
# ║ USAGE:       get_current_driver "0000:01:00.0"
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
get_current_driver() {
	local device=$1
	if [ -L "/sys/bus/pci/devices/${device}/driver" ]; then
		basename "$(readlink -f "/sys/bus/pci/devices/${device}/driver")"
	else
		echo ""
	fi
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Check if device is a VGA device
# ║ USAGE:       is_vga_device "0000:01:00.0"
# ║ RETURNS:     0 if VGA device, 1 otherwise
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
is_vga_device() {
	local device=$1
	local class
	class=$(cat "/sys/bus/pci/devices/${device}/class" 2>/dev/null)
	# VGA compatible controller: 0x0300xx
	# 3D controller: 0x0302xx
	[[ "$class" == 0x03* ]]
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Unbind driver from device
# ║ USAGE:       unbind_driver "0000:01:00.0" "amdgpu"
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
unbind_driver() {
	local device=$1
	local driver=$2

	if [ -n "$driver" ] && [ -e "/sys/bus/pci/drivers/${driver}/unbind" ]; then
		echo "Unbinding driver '$driver' from ${device}"
		echo "${device}" >"/sys/bus/pci/drivers/${driver}/unbind" 2>/dev/null || true
	fi
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Bind driver to device
# ║ USAGE:       bind_driver "0000:01:00.0" "amdgpu"
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
bind_driver() {
	local device=$1
	local driver=$2

	if [ -e "/sys/bus/pci/drivers/${driver}/bind" ]; then
		echo "Binding driver '$driver' to ${device}"
		echo "${device}" >"/sys/bus/pci/drivers/${driver}/bind" 2>/dev/null || true
	fi
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Rebalance IRQs once after binding/unbinding devices
# ║              irqbalance restricts itself to non-isolated CPUs
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
rebalance_irqs() {
	if [ ! -x /usr/sbin/irqbalance ]; then
		return 0
	fi

	if [ -n "$(cat /sys/devices/system/cpu/isolated 2>/dev/null)" ]; then
		echo "Rebalancing IRQs across housekeeping CPUs"
		/usr/sbin/irqbalance --oneshot || echo "Warning: irqbalance --oneshot failed" >&2
	fi
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Start VM - bind passthrough devices to vfio-pci
# ║              Handles AMDGPU driver cycle for VGA devices
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
start_vm() {
	echo "Starting custom AMD 9000 series passthrough script"

	# Detect VGA device from passthrough devices
	VGA_DEVICE=""
	for device in $DEVICES; do
		if is_vga_device "$device"; then
			VGA_DEVICE="$device"
			echo "Detected VGA device: ${VGA_DEVICE}"
			break # Use first VGA device found
		fi
	done

	# Protect iGPU from amdgpu driver (before loading the module)
	for pci_device in /sys/bus/pci/devices/*; do
		device=$(basename "$pci_device")
		class=$(cat "${pci_device}/class" 2>/dev/null)

		# Check if it's a VGA device (class 0x03*)
		if [[ "$class" == 0x03* ]]; then
			# Check if it's NOT in the passthrough list
			if ! echo "$DEVICES" | grep -qw "$device"; then
				echo "Protecting iGPU ${device} from amdgpu driver"
				echo "fake_driver" >"${pci_device}/driver_override"
			fi
		fi
	done

	# Load amdgpu module if VGA device detected (required before binding)
	if [ -n "$VGA_DEVICE" ]; then
		echo "Loading amdgpu kernel module"
		modprobe amdgpu
		sleep 1 # Let module initialize
	fi

	# Step 1: Unbind all passthrough devices from their current drivers
	for device in $DEVICES; do
		current_driver=$(get_current_driver "$device")

		if [ -n "$current_driver" ]; then
			unbind_driver "$device" "$current_driver"
		fi

		# Clean up any existing VFIO IDs
		pciVendor=$(cat "/sys/bus/pci/devices/${device}/vendor" 2>/dev/null)
		pciDevice=$(cat "/sys/bus/pci/devices/${device}/device" 2>/dev/null)
		if [ -n "$pciVendor" ] && [ -n "$pciDevice" ]; then
			echo "$pciVendor $pciDevice" >/sys/bus/pci/drivers/vfio-pci/remove_id 2>/dev/null || true
		fi
	done

	# Step 2: Special handling for VGA device (AMD 9000 series requires driver cycle)
	if [ -n "$VGA_DEVICE" ]; then
		echo "Performing AMDGPU driver cycle for VGA device ${VGA_DEVICE}"

		# Bind amdgpu driver specifically to this device
		echo "Loading amdgpu driver on ${VGA_DEVICE}"
		bind_driver "$VGA_DEVICE" "amdgpu"
		sleep 2 # Let the card initialize

		# Unbind amdgpu driver from the device
		echo "Unloading amdgpu driver from ${VGA_DEVICE}"
		unbind_driver "$VGA_DEVICE" "amdgpu"
	fi

	sleep 2 # Let devices settle after configuration

	# Step 3: Bind all passthrough devices to vfio-pci
	for device in $DEVICES; do
		pciVendor=$(cat "/sys/bus/pci/devices/${device}/vendor" 2>/dev/null)
		pciDevice=$(cat "/sys/bus/pci/devices/${device}/device" 2>/dev/null)

		if [ -n "$pciVendor" ] && [ -n "$pciDevice" ]; then
			echo "Binding vfio-pci to ${pciVendor}:${pciDevice} (${device})"
			echo "$pciVendor $pciDevice" >/sys/bus/pci/drivers/vfio-pci/new_id 2>/dev/null || true
			sleep 2 # Let device settle
		fi
	done

	rebalance_irqs

	echo "Custom AMD 9000 series passthrough script completed"
}

# ╔═══════════════════════════════════════════════════════════════════════════════════╗
# ║ DESCRIPTION: Stop VM - unbind passthrough devices from vfio-pci
# ╚═══════════════════════════════════════════════════════════════════════════════════╝
stop_vm() {
	echo "Starting custom AMD 9000 series stop script"

	# Unbind all devices from vfio-pci
	for device in $DEVICES; do
		if [ -e "/sys/bus/pci/devices/${device}/driver/unbind" ]; then
			echo "Unbinding vfio-pci from ${device}"
			echo "${device}" >"/sys/bus/pci/devices/${device}/driver/unbind" 2>/dev/null || true
		fi

		# Remove VFIO IDs
		pciVendor=$(cat "/sys/bus/pci/devices/${device}/vendor" 2>/dev/null)
		pciDevice=$(cat "/sys/bus/pci/devices/${device}/device" 2>/dev/null)
		if [ -n "$pciVendor" ] && [ -n "$pciDevice" ]; then
			echo "$pciVendor $pciDevice" >/sys/bus/pci/drivers/vfio-pci/remove_id 2>/dev/null || true
		fi
	done

	# Release iGPU protection overrides
	for pci_device in /sys/bus/pci/devices/*; do
		if [ -f "${pci_device}/driver_override" ] &&
			[ "$(cat "${pci_device}/driver_override" 2>/dev/null)" = "fake_driver" ]; then
			echo "Releasing iGPU protection on $(basename "$pci_device")"
			echo "none" >"${pci_device}/driver_override" 2>/dev/null || true
		fi
	done

	rebalance_irqs

	echo "Custom AMD 9000 series stop script completed"
}

if [ "$COMMAND" = "start" ]; then
	start_vm
elif [ "$COMMAND" = "stop" ]; then
	stop_vm
fi

exit 0
