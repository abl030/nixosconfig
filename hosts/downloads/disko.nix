# Root disk of the downloads VM (Proxmox, virtio-scsi). Built as an image on doc1 and
# imported on prom: docs/wiki/infrastructure/vm-provisioning.md
_: {
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/sda";
    imageSize = "20G";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          priority = 1;
          type = "EF00";
          size = "512M";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = ["umask=0077"];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };
}
