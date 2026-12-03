terraform {
  required_version = ">= 1.6"

  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
      # Pinned to what `terraform init` actually resolved, not to a number
      # typed from memory. ~> 3.6 accepts 3.6.x and later 3.x, never 4.x,
      # because a major version is where a provider is allowed to break you.
      version = "~> 3.6"
    }
  }
}
