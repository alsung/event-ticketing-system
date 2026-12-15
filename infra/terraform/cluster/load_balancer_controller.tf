# The AWS Load Balancer Controller watches Ingress objects and creates an
# Application Load Balancer for them. It needs AWS permissions to do that,
# granted through EKS Pod Identity: an IAM role bound to the controller's
# Kubernetes service account, so no node or other pod gets those permissions.
#
# lb-controller-iam-policy.json is copied unchanged from the controller's
# repository at the same version as the Helm chart below:
# https://github.com/kubernetes-sigs/aws-load-balancer-controller/blob/v3.7.1/docs/install/iam_policy.json

locals {
  lb_controller_version = "3.7.1"
  lb_controller_sa      = "aws-load-balancer-controller"
}

data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_policy" "lb_controller" {
  name   = "${var.name}-lb-controller"
  policy = file("${path.module}/lb-controller-iam-policy.json")
}

resource "aws_iam_role" "lb_controller" {
  name               = "${var.name}-lb-controller"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_iam_role_policy_attachment" "lb_controller" {
  role       = aws_iam_role.lb_controller.name
  policy_arn = aws_iam_policy.lb_controller.arn
}

resource "aws_eks_pod_identity_association" "lb_controller" {
  cluster_name    = aws_eks_cluster.this.name
  namespace       = "kube-system"
  service_account = local.lb_controller_sa
  role_arn        = aws_iam_role.lb_controller.arn

  depends_on = [aws_eks_addon.pod_identity_agent]
}

resource "helm_release" "lb_controller" {
  name       = "aws-load-balancer-controller"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = local.lb_controller_version
  namespace  = "kube-system"

  values = [yamlencode({
    clusterName = aws_eks_cluster.this.name
    region      = var.region
    # Passed explicitly so the controller does not need to read them from the
    # instance metadata service, which pods cannot reach by default on AL2023.
    vpcId = aws_vpc.this.id
    serviceAccount = {
      create = true
      name   = local.lb_controller_sa
    }
  })]

  depends_on = [
    aws_eks_pod_identity_association.lb_controller,
    aws_eks_addon.coredns,
  ]
}
