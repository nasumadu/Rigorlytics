# Adopt the namespace that already exists, rather than creating one.
# The import block is declarative: `terraform plan` shows what WOULD be
# adopted and how the live object differs from this description, without
# changing anything.
import {
  to = kubernetes_namespace_v1.rigorlytics
  id = "rigorlytics"
}

resource "kubernetes_namespace_v1" "rigorlytics" {
  metadata {
    name = "rigorlytics"

    labels = {
      "name"                                       = "rigorlytics"
      "kubernetes.io/metadata.name"                = "rigorlytics"
      "pod-security.kubernetes.io/enforce"         = "restricted"
      "pod-security.kubernetes.io/enforce-version" = "latest"
      "pod-security.kubernetes.io/audit"           = "restricted"
      "pod-security.kubernetes.io/warn"            = "restricted"
    }
  }
}
