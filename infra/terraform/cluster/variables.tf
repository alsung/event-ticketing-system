variable "region" {
  description = "AWS region. us-east-1 is among the cheapest for everything used here."
  type        = string
  default     = "us-east-1"
}

variable "name" {
  description = "Prefix for every resource name."
  type        = string
  default     = "eventmaster"
}

variable "kubernetes_version" {
  # Pick a version in EKS standard support. A version past standard support
  # moves to extended support, which costs six times as much per cluster hour.
  # `aws eks describe-cluster-versions` lists versions and their end dates.
  description = "EKS Kubernetes version."
  type        = string
  default     = "1.36"
}

variable "node_instance_type" {
  # Graviton (arm64): cheaper than the equivalent x86 type, and the image
  # workflow builds arm64 images for it.
  description = "EC2 instance type for the worker nodes."
  type        = string
  default     = "t4g.medium"
}

variable "node_count" {
  description = "Number of worker nodes."
  type        = number
  default     = 2
}

variable "node_capacity_type" {
  # SPOT is roughly 60-70% cheaper per node, but AWS can reclaim a node with two
  # minutes' notice. Fine for a load test you can rerun, annoying mid-demo.
  description = "ON_DEMAND or SPOT."
  type        = string
  default     = "ON_DEMAND"

  validation {
    condition     = contains(["ON_DEMAND", "SPOT"], var.node_capacity_type)
    error_message = "node_capacity_type must be ON_DEMAND or SPOT."
  }
}

variable "db_instance_class" {
  description = "RDS instance class."
  type        = string
  default     = "db.t4g.micro"
}

variable "stripe_secret_key" {
  # Leave empty to run ticket-service with its fake payment provider. With a
  # key, use a Stripe *test* key (sk_test_...), never a live one.
  description = "Stripe test secret key for ticket-service. Empty means the fake provider."
  type        = string
  default     = ""
  sensitive   = true
}
