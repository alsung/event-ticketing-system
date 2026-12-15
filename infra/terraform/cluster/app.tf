# The application's namespace and its secret. Terraform owns these because it
# is the only place that knows the generated database password and endpoint;
# everything else in the namespace comes from infra/k8s via kubectl.
#
# The values do pass through Terraform state, which is why the state bucket is
# encrypted and private. Syncing from AWS Secrets Manager (External Secrets
# Operator or the Secrets Store CSI driver) would keep them out of state, at
# the cost of another controller to run.

resource "random_password" "jwt" {
  length  = 48
  special = false
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = "eventmaster"
  }

  depends_on = [aws_eks_node_group.default]
}

resource "kubernetes_secret_v1" "app" {
  metadata {
    name      = "eventmaster"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }

  data = {
    # sslmode=require: traffic to RDS is encrypted. The services already pass
    # DATABASE_URL straight to pgx, so no code change is needed for this.
    DATABASE_URL      = "postgres://${aws_db_instance.this.username}:${random_password.db.result}@${aws_db_instance.this.endpoint}/${aws_db_instance.this.db_name}?sslmode=require"
    JWT_SECRET        = random_password.jwt.result
    STRIPE_SECRET_KEY = var.stripe_secret_key
  }
}
