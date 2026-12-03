# Namespace guard rails. The quota caps what the namespace can ever
# consume; the limit range gives every container a default request
# and limit, so a pod that declares neither cannot starve the node.

resource "kubernetes_resource_quota_v1" "rigorlytics_quota" {
  metadata {
    name      = "rigorlytics-quota"
    namespace = "rigorlytics"
  }
  spec {
    hard = {
      "limits.cpu"             = "4"
      "limits.memory"          = "4Gi"
      persistentvolumeclaims   = "4"
      pods                     = "20"
      "requests.cpu"           = "2"
      "requests.memory"        = "2Gi"
      "services.loadbalancers" = "1"
    }
  }
}

resource "kubernetes_limit_range_v1" "rigorlytics_limits" {
  metadata {
    name      = "rigorlytics-limits"
    namespace = "rigorlytics"
  }
  spec {
    limit {
      default = {
        cpu    = "500m"
        memory = "512Mi"
      }
      default_request = {
        cpu    = "100m"
        memory = "128Mi"
      }
      max = {
        cpu    = "2"
        memory = "2Gi"
      }
      min = {
        cpu    = "50m"
        memory = "64Mi"
      }
      type = "Container"
    }
  }
}
