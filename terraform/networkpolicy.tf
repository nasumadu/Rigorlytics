# Default deny, then four explicit allows. The egress policy blocks
# link-local (169.254.0.0/16) alongside RFC1918, which is what stops
# a compromised pod reaching a cloud metadata endpoint.

resource "kubernetes_network_policy_v1" "default_deny_all" {
  metadata {
    name      = "default-deny-all"
    namespace = "rigorlytics"
  }
  spec {
    policy_types = ["Ingress", "Egress"]
    pod_selector {
    }
  }
}

resource "kubernetes_network_policy_v1" "allow_web_egress_external" {
  metadata {
    name      = "allow-web-egress-external"
    namespace = "rigorlytics"
  }
  spec {
    policy_types = ["Egress"]
    egress {
      ports {
        port     = "443"
        protocol = "TCP"
      }
      ports {
        port     = "5432"
        protocol = "TCP"
      }
      to {
        ip_block {
          cidr   = "0.0.0.0/0"
          except = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]
        }
      }
    }
    pod_selector {
      match_labels = {
        "app.kubernetes.io/component" = "web"
        "app.kubernetes.io/name"      = "rigorlytics"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "allow_dns_egress" {
  metadata {
    name      = "allow-dns-egress"
    namespace = "rigorlytics"
  }
  spec {
    policy_types = ["Egress"]
    egress {
      ports {
        port     = "53"
        protocol = "UDP"
      }
      ports {
        port     = "53"
        protocol = "TCP"
      }
      to {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
      }
    }
    pod_selector {
    }
  }
}

resource "kubernetes_network_policy_v1" "allow_ingress_to_web" {
  metadata {
    name      = "allow-ingress-to-web"
    namespace = "rigorlytics"
  }
  spec {
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "kube-system"
          }
        }
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
    }
    pod_selector {
      match_labels = {
        "app.kubernetes.io/component" = "web"
        "app.kubernetes.io/name"      = "rigorlytics"
      }
    }
  }
}
