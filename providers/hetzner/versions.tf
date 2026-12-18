terraform {
  required_version = ">= 1.8.0"

  required_providers {
    hcloud = {
      source  = "hetznercloud/hcloud"
      version = "~> 1.49"
    }
    local = {
      source  = "hashicorp/local"
      version = "~> 2.5"
    }
  }

  # Remote state backend (configure via backend.hcl, see backend.hcl.example).
  # Defaults to S3-compatible storage (Cloudflare R2, Yandex Object Storage, AWS S3, MinIO).
  backend "s3" {}

  # Optional: OpenTofu native client-side state encryption.
  # Uncomment and set TF_VAR_state_encryption_passphrase (>= 16 chars) when using remote state.
  #
  # encryption {
  #   key_provider "pbkdf2" "state_key" {
  #     passphrase = var.state_encryption_passphrase
  #   }
  #   method "aes_gcm" "state_method" {
  #     keys = key_provider.pbkdf2.state_key
  #   }
  #   state {
  #     method   = method.aes_gcm.state_method
  #     enforced = true
  #   }
  # }
}

provider "hcloud" {
  # Reads HCLOUD_TOKEN from environment automatically.
}
