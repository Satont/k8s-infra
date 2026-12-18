variable "cluster_name" {
  description = "Short cluster prefix used for Hetzner resource names (e.g. prod, eu1)"
  type        = string
  default     = "k8s"
}

variable "location" {
  description = "Default Hetzner datacenter location (nbg1, hel1, fsn1). Keep all nodes of a cluster in ONE location for <1ms RTT (critical for etcd and synchronous CNPG)."
  type        = string
  default     = "nbg1"
}

variable "network_zone" {
  description = "Hetzner private network zone"
  type        = string
  default     = "eu-central"
}

variable "network_cidr" {
  description = "CIDR of the Hetzner Private Network"
  type        = string
  default     = "10.0.0.0/16"
}

variable "subnet_cidr" {
  description = "CIDR of the cluster subnet inside the Private Network"
  type        = string
  default     = "10.0.2.0/24"
}

variable "image" {
  description = "OS image for all nodes"
  type        = string
  default     = "debian-13"
}

variable "ssh_key_names" {
  description = "Names of existing SSH keys in Hetzner Cloud Console to attach to every server"
  type        = list(string)
}

variable "ssh_allowed_cidrs" {
  description = "CIDRs allowed to connect to SSH (port 22). Restrict to your IP/VPN in production."
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
}

variable "ingress_allowed_cidrs" {
  description = "CIDRs allowed to connect to HTTP/HTTPS (80/443) on ingress nodes. Populate with Tencent Cloud EdgeOne/CDN origin CIDRs to block direct origin bypass."
  type        = list(string)
  default     = ["0.0.0.0/0", "::/0"]
}

variable "enable_ipv4_on_private_pools" {
  description = "Attach public IPv4 to non-ingress pools (db/workers). Keep false to run private-only nodes behind the CP NAT gateway (saves Primary IP quota & €0.50/mo per node)."
  type        = bool
  default     = false
}

variable "enable_ipv6" {
  description = "Attach public IPv6 to public nodes. Keep false to conserve Hetzner Primary IP quota."
  type        = bool
  default     = false
}

variable "enable_nat_gateway" {
  description = "Create a Hetzner Private Network default route (0.0.0.0/0) through the first control-plane node so private-only db/worker nodes have outbound internet."
  type        = bool
  default     = true
}

variable "create_load_balancer" {
  description = "Optional: create a Hetzner Cloud LB11 in front of ingress nodes (80/443). Leave false when Tencent Cloud EdgeOne/CDN balances directly to ingress node IPs."
  type        = bool
  default     = false
}

variable "load_balancer_type" {
  description = "Hetzner Load Balancer type when create_load_balancer = true"
  type        = string
  default     = "lb11"
}

variable "load_balancer_proxy_protocol" {
  description = "Enable PROXY protocol on Hetzner LB. Only enable if you also enable ports.web/websecure.proxyProtocol.trustedIPs in platform/apps/traefik.yaml."
  type        = bool
  default     = false
}

variable "node_pools" {
  description = <<-EOT
    Map of node pools keyed by pool name.
    ALWAYS name nodes explicitly (for_each) instead of using numeric counts so removing one node never shifts/recreates others.
    Supported ansible_group values: "control_plane", "db", "workers".
  EOT
  type = map(object({
    ansible_group   = string
    server_type     = string
    location        = optional(string)
    placement_group = optional(bool, true)
    ingress         = optional(bool, false)
    public_ipv4     = optional(bool)
    k8s_labels      = optional(map(string), {})
    k8s_taints      = optional(list(string), [])
    nodes = map(object({
      private_ip  = string
      server_type = optional(string)
      location    = optional(string)
    }))
  }))
}

variable "inventory_output_path" {
  description = "Relative path where OpenTofu renders the Ansible inventory.yml"
  type        = string
  default     = "../../ansible/inventory.yml"
}

variable "state_encryption_passphrase" {
  description = "Optional passphrase for OpenTofu client-side state encryption"
  type        = string
  sensitive   = true
  default     = ""
}
