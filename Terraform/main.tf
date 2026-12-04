variable "master_pool_path" {
  description = "The absolute path on the host for the master KVM storage pool"
  type        = string
  default     = "/mnt/s/kvm_master"
}

variable "worker_pool_path" {
  description = "The absolute path on the host for the worker KVM storage pool"
  type        = string
  default     = "/mnt/h/kvm_worker"
}

variable "ssh_public_key_path" {
  description = "Path to the public SSH key for Ansible injection"
  type        = string
  default     = "~/.ssh/ansible.pub"

  validation {
    condition     = can(regex("^(ssh-ed25519|sk-ssh-ed25519@openssh\\.com)\\s+", trimspace(file(pathexpand(var.ssh_public_key_path)))))
    error_message = "Only Ed25519 SSH public keys are allowed."
  }
}

variable "create_k8s_network" {
  description = "Set to true to create the k8s_network, false if it already exists outside this state"
  type        = bool
  default     = true
}

###############################################
#Provider Setup
###############################################
terraform {
  required_providers {
    libvirt = {
      source  = "dmacvicar/libvirt"
      version = "~> 0.8.2"
    }
  }
}

# Connect to the local KVM daemon inside WSL2
provider "libvirt" {
  uri = "qemu:///system"
}

###############################################
#Networking
###############################################
resource "libvirt_network" "k8s_net" {
  count     = var.create_k8s_network ? 1 : 0

  name      = "k8s_network"
  mode      = "nat"
  domain    = "k8s.local"
  addresses = ["10.17.3.0/24"]
  dhcp {
    enabled = true
  }
}

###############################################
#Storage Pools
###############################################
resource "libvirt_pool" "master_pool" {
  name = "master_pool"
  type = "dir"
  path = var.master_pool_path
}

resource "libvirt_pool" "worker_pool" {
  name = "worker_pool"
  type = "dir"
  path = var.worker_pool_path
}

###############################################
#The OS Images
###############################################
resource "libvirt_volume" "ubuntu_base_master" {
  name   = "ubuntu-base-master.qcow2"
  pool   = libvirt_pool.master_pool.name
  source = "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
  format = "qcow2"
}

resource "libvirt_volume" "ubuntu_base_worker" {
  name   = "ubuntu-base-worker.qcow2"
  pool   = libvirt_pool.worker_pool.name
  source = "https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-amd64.img"
  format = "qcow2"
}

###############################################
#The Actual Disks
###############################################
resource "libvirt_volume" "master_disk" {
  name           = "master-disk.qcow2"
  pool           = libvirt_pool.master_pool.name
  base_volume_id = libvirt_volume.ubuntu_base_master.id
  size           = 25 * 1024 * 1024 * 1024 # 25 GB
}

resource "libvirt_volume" "master_openebs_disk" {
  name   = "master-openebs-disk.qcow2"
  pool   = libvirt_pool.master_pool.name
  size   = 70 * 1024 * 1024 * 1024 # 70 GB
  format = "qcow2"
}

resource "libvirt_volume" "worker_disk" {
  name           = "worker-disk.qcow2"
  pool           = libvirt_pool.worker_pool.name
  base_volume_id = libvirt_volume.ubuntu_base_worker.id
  size           = 50 * 1024 * 1024 * 1024 # 50 GB
}

###############################################
#Bootstrapping
###############################################
resource "libvirt_cloudinit_disk" "commoninit_master" {
  name      = "commoninit_master.iso"
  pool      = libvirt_pool.master_pool.name
  user_data = templatefile("${path.module}/cloud_init.tftpl", {
    hostname = "master"
    pub_key  = trimspace(file(pathexpand(var.ssh_public_key_path)))
  })
}

resource "libvirt_cloudinit_disk" "commoninit_worker" {
  name      = "commoninit_worker.iso"
  pool      = libvirt_pool.worker_pool.name
  user_data = templatefile("${path.module}/cloud_init.tftpl", {
    hostname = "worker"
    pub_key  = trimspace(file(pathexpand(var.ssh_public_key_path)))
  })
}

###############################################
#The Virtual Machines
###############################################
# Master Node
resource "libvirt_domain" "k8s_master" {
  name       = "k8s-master"
  memory     = "16384" # 16 GB
  vcpu       = 5       # 5 processors
  depends_on = [libvirt_network.k8s_net]

  cpu {
    mode = "host-passthrough"
  }

  cloudinit = libvirt_cloudinit_disk.commoninit_master.id

  network_interface {
    network_name   = "k8s_network"
    addresses      = ["10.17.3.10"]
    wait_for_lease = true
  }

  # Primary Disk
  disk {
    volume_id = libvirt_volume.master_disk.id
  }

  # Secondary Disk
  disk {
    volume_id = libvirt_volume.master_openebs_disk.id
  }

  console {
    type        = "pty"
    target_port = "0"
    target_type = "serial"
  }
}

# Worker Node
resource "libvirt_domain" "k8s_worker" {
  name       = "k8s-worker"
  memory     = "16384" # 16 GB
  vcpu       = 5       # 5 processors
  depends_on = [libvirt_network.k8s_net]

  cpu {
    mode = "host-passthrough"
  }

  cloudinit = libvirt_cloudinit_disk.commoninit_worker.id

  network_interface {
    network_name   = "k8s_network"
    addresses      = ["10.17.3.20"]
    wait_for_lease = true
  }

  # Primary Disk
  disk {
    volume_id = libvirt_volume.worker_disk.id
  }

  console {
    type        = "pty"
    target_port = "0"
    target_type = "serial"
  }
}
