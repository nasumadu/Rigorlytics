# Least privilege for the web workload. The role grants one verb on
# one named ConfigMap - not the resource type, the single object.

resource "kubernetes_service_account_v1" "rigorlytics_web" {
  automount_service_account_token = false
  metadata {
    name      = "rigorlytics-web"
    namespace = "rigorlytics"
  }
}

resource "kubernetes_role_v1" "rigorlytics_config_reader" {
  metadata {
    annotations = null
    labels      = null
    name        = "rigorlytics-config-reader"
    namespace   = "rigorlytics"
  }
  rule {
    api_groups     = [""]
    resource_names = ["rigorlytics-config"]
    resources      = ["configmaps"]
    verbs          = ["get"]
  }
}
