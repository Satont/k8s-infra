output "nodes" {
  description = "All cluster nodes with public and private IPs"
  value = {
    for name, srv in hcloud_server.node : name => {
      public_ipv4 = srv.ipv4_address
      public_ipv6 = srv.ipv6_address
      private_ip  = local.nodes[name].private_ip
      role        = local.nodes[name].ansible_group
      ingress     = local.nodes[name].ingress
      location    = srv.location
      server_type = srv.server_type
    }
  }
}

output "ingress_origins" {
  description = "Public IPv4 addresses of ingress nodes to configure as origins in Tencent Cloud EdgeOne/CDN (ports 80/443)"
  value = [
    for name, cfg in local.nodes : hcloud_server.node[name].ipv4_address
    if cfg.ingress && hcloud_server.node[name].ipv4_address != ""
  ]
}

output "load_balancer_ipv4" {
  description = "Optional Hetzner Load Balancer IPv4 (null when create_load_balancer = false)"
  value       = var.create_load_balancer ? hcloud_load_balancer.ingress[0].ipv4 : null
}
