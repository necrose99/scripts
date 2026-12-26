qemu-system-riscv64 \
  -machine virt -cpu rv64 -m 8G -smp 4 \
  -bios /usr/share/opensbi/lp64/generic/firmware/fw_jump.bin \
  -kernel /usr/share/u-boot/qemu-riscv64_smode/u-boot.bin \
  -drive file=/var/tmp/catalyst/builds/23.0-hardened/s4-xfce-desktop-*.qcow2,format=qcow2,if=none,id=hd0 \
  -device virtio-blk-pci,drive=hd0 \
  -device virtio-gpu-pci \
  -device qemu-xhci -device usb-kbd -device usb-tablet \
  -netdev user,id=net0 -device virtio-net-pci,netdev=net0
