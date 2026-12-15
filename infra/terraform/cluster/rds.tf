# Postgres on RDS, sized and configured for a cluster that is created and
# destroyed around each demo: single-AZ, no backups, no final snapshot. Each of
# those would be the wrong call for real data; here the data is a seed fixture
# that `make aws-seed` recreates in seconds.

resource "random_password" "db" {
  length = 32
  # Kept URL-safe because it is embedded in a postgres:// connection URL.
  special = false
}

resource "aws_db_subnet_group" "this" {
  name       = var.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "Postgres, reachable only from the EKS cluster"
  vpc_id      = aws_vpc.this.id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_cluster" {
  security_group_id = aws_security_group.db.id
  description       = "Postgres from EKS nodes and pods"
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  # EKS attaches this cluster security group to managed nodes, and pods use the
  # node's security groups, so this admits every pod and nothing else.
  referenced_security_group_id = aws_eks_cluster.this.vpc_config[0].cluster_security_group_id
}

resource "aws_db_instance" "this" {
  identifier     = var.name
  engine         = "postgres"
  engine_version = "15" # matches docker-compose; RDS picks the latest 15.x
  instance_class = var.db_instance_class

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "event_ticketing"
  username = "eventmaster"
  password = random_password.db.result

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = false

  backup_retention_period = 0
  skip_final_snapshot     = true
  deletion_protection     = false
  apply_immediately       = true
}
