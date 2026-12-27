locals {
  # Flatten node_pools into a map keyed by explicit node name (safe for_each!).
  nodes = merge([
    for pool_name, pool in var.node_pools : {
      for node_name, node in pool.nodes : node_name => {
        pool_name       = pool_name
        ansible_group   = pool.ansible_group
        server_type     = coalesce(node.server_type, pool.server_type)
        location        = coalesce(node.location, pool.location, var.location)
        private_ip      = node.private_ip
        placement_group = pool.placement_group
        ingress         = pool.ingress
        public_ipv4     = pool.public_ipv4 != null ? pool.public_ipv4 : (pool.ingress || pool.ansible_group == "control_plane" ? true : var.enable_ipv4_on_private_pools)
        k8s_labels = merge(
          {
            "node-pool" = pool_name
            "role"      = pool.ansible_group
          },
          pool.ingress ? { "ingress" = "true" } : {},
          pool.k8s_labels,
        )
        k8s_taints = pool.k8s_taints
      }
    }
  ]...)

  placement_pools = {
    for pool_name, pool in var.node_pools : pool_name => pool
    if pool.placement_group
  }

  cp_node_names  = sort([for name, cfg in local.nodes : name if cfg.ansible_group == "control_plane"])
  nat_gateway_id = local.cp_node_names[0]
  nat_gateway_ip = local.nodes[local.nat_gateway_id].private_ip
}

# --- SSH Keys (existing in Hetzner Cloud Console) ---
data "hcloud_ssh_key" "this" {
  for_each = toset(var.ssh_key_names)
  name     = each.value
}

# --- Private Network ---
resource "hcloud_network" "cluster" {
  name     = "${var.cluster_name}-net"
  ip_range = var.network_cidr
}

resource "hcloud_network_subnet" "cluster" {
  network_id   = hcloud_network.cluster.id
  type         = "cloud"
  network_zone = var.network_zone
  ip_range     = var.subnet_cidr
}

# --- Placement Groups (spread across physical hypervisors per pool) ---
resource "hcloud_placement_group" "pool" {
  for_each = local.placement_pools
  name     = "${var.cluster_name}-${each.key}"
  type     = "spread"
  labels = {
    cluster = var.cluster_name
    pool    = each.key
  }
}

# --- Cloud Firewalls ---
# Base firewall: SSH + ICMP only on public interface.
# All cluster traffic (6443, etcd, flannel/VXLAN, kubelet, Postgres) stays strictly on Private Network / Tailscale.
resource "hcloud_firewall" "base" {
  name = "${var.cluster_name}-base"

  rule {
    description = "SSH access"
    direction   = "in"
    protocol    = "tcp"
    port        = "22"
    source_ips  = var.ssh_allowed_cidrs
  }

  rule {
    description = "ICMP ping"
    direction   = "in"
    protocol    = "icmp"
    source_ips  = ["0.0.0.0/0", "::/0"]
  }
}

# Ingress firewall: direct HTTP/HTTPS (80/443) for Tencent Cloud EdgeOne/CDN (or direct public traffic).
resource "hcloud_firewall" "ingress" {
  name = "${var.cluster_name}-ingress"

  rule {
    description = "HTTP direct ingress (Tencent Cloud -> Traefik)"
    direction   = "in"
    protocol    = "tcp"
    port        = "80"
    source_ips  = var.ingress_allowed_cidrs
  }

  rule {
    description = "HTTPS direct ingress (Tencent Cloud -> Traefik)"
    direction   = "in"
    protocol    = "tcp"
    port        = "443"
    source_ips  = var.ingress_allowed_cidrs
  }

  rule {
    description = "RTMP ingest (OBS -> Traefik -> OvenMediaEngine)"
    direction   = "in"
    protocol    = "tcp"
    port        = "1935"
    source_ips  = var.ingress_allowed_cidrs
  }
}

# --- Servers (keyed by explicit node name!) ---
resource "hcloud_server" "node" {
  for_each = local.nodes

  name               = "${var.cluster_name}-${each.key}"
  server_type        = each.value.server_type
  image              = var.image
  location           = each.value.location
  ssh_keys           = [for k in data.hcloud_ssh_key.this : k.id]
  placement_group_id = each.value.placement_group ? hcloud_placement_group.pool[each.value.pool_name].id : null

  firewall_ids = each.value.public_ipv4 ? concat(
    [hcloud_firewall.base.id],
    each.value.ingress ? [hcloud_firewall.ingress.id] : [],
  ) : []

  public_net {
    ipv4_enabled = each.value.public_ipv4
    ipv6_enabled = each.value.public_ipv4 && var.enable_ipv6
  }

  network {
    network_id = hcloud_network.cluster.id
    ip         = each.value.private_ip
  }

  labels = {
    cluster = var.cluster_name
    pool    = each.value.pool_name
    role    = each.value.ansible_group
    ingress = tostring(each.value.ingress)
  }

  depends_on = [hcloud_network_subnet.cluster]

  lifecycle {
    ignore_changes = [ssh_keys, image]
  }
}

# --- Optional Hetzner Cloud Load Balancer (off by default for zero vendor lock-in) ---
resource "hcloud_load_balancer" "ingress" {
  count              = var.create_load_balancer ? 1 : 0
  name               = "${var.cluster_name}-ingress-lb"
  load_balancer_type = var.load_balancer_type
  location           = var.location
}

resource "hcloud_load_balancer_network" "ingress" {
  count            = var.create_load_balancer ? 1 : 0
  load_balancer_id = hcloud_load_balancer.ingress[0].id
  network_id       = hcloud_network.cluster.id
}

resource "hcloud_load_balancer_target" "ingress" {
  count            = var.create_load_balancer ? 1 : 0
  type             = "label_selector"
  load_balancer_id = hcloud_load_balancer.ingress[0].id
  label_selector   = "cluster=${var.cluster_name},ingress=true"
  use_private_ip   = true
  depends_on       = [hcloud_load_balancer_network.ingress]
}

resource "hcloud_load_balancer_service" "http" {
  count            = var.create_load_balancer ? 1 : 0
  load_balancer_id = hcloud_load_balancer.ingress[0].id
  protocol         = "tcp"
  listen_port      = 80
  destination_port = 80
  proxyprotocol    = var.load_balancer_proxy_protocol

  health_check {
    protocol = "tcp"
    port     = 80
    interval = 5
    timeout  = 3
    retries  = 2
  }
}

resource "hcloud_load_balancer_service" "https" {
  count            = var.create_load_balancer ? 1 : 0
  load_balancer_id = hcloud_load_balancer.ingress[0].id
  protocol         = "tcp"
  listen_port      = 443
  destination_port = 443
  proxyprotocol    = var.load_balancer_proxy_protocol

  health_check {
    protocol = "tcp"
    port     = 443
    interval = 5
    timeout  = 3
    retries  = 2
  }
}

resource "hcloud_load_balancer_service" "rtmp" {
  count            = var.create_load_balancer ? 1 : 0
  load_balancer_id = hcloud_load_balancer.ingress[0].id
  protocol         = "tcp"
  listen_port      = 1935
  destination_port = 1935
  proxyprotocol    = false

  health_check {
    protocol = "tcp"
    port     = 1935
    interval = 5
    timeout  = 3
    retries  = 2
  }
}

# --- Optional NAT Gateway route for private-only pools (db/workers without public IP) ---
# Bootstraps outbound 0.0.0.0/0 from the Hetzner Private Network via the first control-plane node.
# Ansible enables nftables MASQUERADE on all control-plane nodes (`cp-1..3`) and configures
# `default via 10.0.0.1` on private nodes; the in-cluster `hcloud-nat-failover` controller
# dynamically switches `gateway` to the active control-plane Lease leader on failure.
resource "hcloud_network_route" "nat_gateway" {
  count       = var.enable_nat_gateway ? 1 : 0
  network_id  = hcloud_network.cluster.id
  destination = "0.0.0.0/0"
  gateway     = local.nat_gateway_ip
  depends_on  = [hcloud_network_subnet.cluster, hcloud_server.node]

  lifecycle {
    ignore_changes = [gateway]
  }
}

# --- Render provider-agnostic Ansible inventory.yml ---
resource "local_file" "ansible_inventory" {
  filename        = "${path.module}/${var.inventory_output_path}"
  file_permission = "0600"
  content = templatefile("${path.module}/templates/inventory.yml.tftpl", {
    cluster_name = var.cluster_name
    bastion_hosts = [
      for name in local.cp_node_names : hcloud_server.node[name].ipv4_address
      if local.nodes[name].public_ipv4
    ]
    nat_gateway_id = local.nat_gateway_id
    nat_enabled    = var.enable_nat_gateway
    nat_subnet_gw  = cidrhost(var.network_cidr, 1)
    nodes = {
      for name, cfg in local.nodes : name => {
        has_public_ip = cfg.public_ipv4
        ansible_host  = cfg.public_ipv4 ? hcloud_server.node[name].ipv4_address : cfg.private_ip
        private_ip    = cfg.private_ip
        ansible_group = cfg.ansible_group
        ingress       = cfg.ingress
        k8s_labels    = cfg.k8s_labels
        k8s_taints    = cfg.k8s_taints
      }
    }
  })
}
