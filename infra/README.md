# Running EventMaster on AWS

The same stack as `docker compose`, on Amazon EKS and RDS, written as Terraform
and Kubernetes manifests. It is built to be **created for a demo or a load test
and destroyed afterwards**, so it costs nothing while you are not using it.

```
                 internet
                    │
        Application Load Balancer          (created by the AWS Load Balancer Controller)
          /api/*  │        │  /*
                  ▼        ▼
 ┌─ EKS (2 × t4g.medium, public subnets) ─────────────────────────────────┐
 │  api-gateway ──► user-service · event-service · ticket-service        │
 │      frontend (Next.js)          kafka (1 broker)  ◄── outbox relay    │
 │      migrate (Job)               notification-worker ◄── consumer      │
 └───────────────────────────────────┬────────────────────────────────────┘
                                     │ 5432, from the cluster only
                     RDS Postgres 15 (db.t4g.micro, private subnets)
```

## What it costs

Prices for us-east-1, checked on 2026-12-14 on aws.amazon.com. They change, so
check again before relying on them.

| Piece | Hourly |
|---|---|
| EKS control plane | $0.10 |
| 2 × t4g.medium nodes | $0.067 |
| RDS db.t4g.micro, single-AZ | $0.016 |
| Application Load Balancer (idle) | about $0.023 |
| Public IPv4 addresses (nodes + load balancer), $0.005 each | about $0.02 |
| EBS volumes and RDS storage | a few cents a day |
| **Total while up** | **about $0.25–0.30** |

Ten three-hour sessions a month come to roughly $8–9. Left running for a whole
month it would be about $200, which is what the budget alert is for.

New AWS accounts get free-tier credits that can cover this, but check what your
account's plan allows: the free plan limits which services you can use, and EKS
may need the paid plan (which gets the credits too).

### Choices made to keep it cheap

- **No NAT gateway** (about $33 a month just to exist). Nodes sit in public
  subnets with public IPs; security groups still keep everything but the load
  balancer closed to the internet. RDS is in private subnets with no internet
  route at all.
- **Kafka runs in the cluster** instead of Amazon MSK, whose smallest cluster
  costs more than everything else here combined. The transactional outbox means
  a single broker costs throughput headroom, not messages.
- **Graviton (arm64)** nodes and database, cheaper than the x86 equivalents.
- **Images on GitHub Container Registry**, free for a public repository, instead
  of ECR.
- **No control plane logging, no RDS backups or final snapshot.** Each is the
  wrong call for real data. Here the data is a seed fixture.

## Layout

| Path | What it is |
|---|---|
| `terraform/bootstrap/` | Applied once per account and kept: the S3 bucket for Terraform state, and a monthly budget with email alerts. Local state. |
| `terraform/cluster/` | Created and destroyed each session: VPC, EKS, node group, add-ons, the load balancer controller (Helm), RDS, and the app's namespace and Secret. State in S3, locked with S3's own lock file. |
| `k8s/` | Kustomize manifests for the app: the four services, the worker, the frontend, Kafka, the migration Job and the Ingress. |
| `../.github/workflows/images.yml` | Builds every image (arm64, plus amd64 for the Go ones) and pushes it to GHCR, tagged with the commit SHA. |
| `../.github/workflows/infra.yml` | `terraform fmt` and `validate` for both stacks, and schema validation of the rendered manifests. No AWS access. |

## Before the first run

1. **An AWS account**, and an IAM user or SSO role with admin rights, signed in
   with the AWS CLI (`aws sts get-caller-identity` should print your account).
2. **Tools:** AWS CLI v2, Terraform 1.10 or newer, kubectl, and Docker for the
   load test only.
3. **Images.** Push this branch (or merge it) so the Images workflow runs. The
   first push creates seven packages under your GitHub profile; open each one's
   package settings and set its visibility to public, otherwise the cluster
   cannot pull them.
4. **Optional, Stripe test mode.** Without keys, ticket-service uses its fake
   payment provider and the browser checkout shows "Stripe is not configured";
   the API and the load test still work. With keys: add your publishable key as
   a repository variable named `STRIPE_PUBLISHABLE_KEY` (Settings → Secrets and
   variables → Actions → Variables) and rerun the Images workflow, and pass the
   secret test key at apply time with `TF_VAR_stripe_secret_key=sk_test_...`.
   Only ever test keys.
5. **Bootstrap once:**

   ```bash
   make aws-bootstrap ALERT_EMAIL=you@example.com
   ```

   AWS emails a confirmation for the budget alerts; confirm it.

## Each session

```bash
make aws-up       # Terraform apply, kubeconfig, deploy. About 20 minutes, mostly EKS.
make aws-seed     # demo data: 1 event, 50 tickets, admin@example.com / password123
make aws-url      # the app's address
make aws-load     # optional: 100 virtual users race for 50 tickets, through the ALB

make aws-down     # delete the load balancer, then destroy everything
make aws-status   # confirm nothing is left running
```

To deploy one specific build rather than `latest`:
`make aws-deploy IMAGE_TAG=<full commit sha>`.

**Always finish with `make aws-down` and `make aws-status`.** The load balancer
is created by a controller inside the cluster, not by Terraform, so Terraform
alone cannot remove it; `aws-down` deletes the Ingress first and waits for the
load balancer to go.

## How the pieces fit

- **One origin.** The load balancer sends `/api/*` to the gateway and everything
  else to the frontend. The frontend image is built with
  `NEXT_PUBLIC_GATEWAY_URL=/api`, so the browser calls the API on the address it
  loaded the page from and CORS never comes into play. The load balancer does
  not rewrite paths, so the gateway strips the prefix itself (`API_PREFIX=/api`).
  Server Components skip the load balancer and call the gateway inside the
  cluster.
- **Secrets.** Terraform generates the database password and JWT secret and
  writes them, with the RDS endpoint, into a Kubernetes Secret. They pass
  through Terraform state, which is why the state bucket is private and
  encrypted. Syncing from AWS Secrets Manager would keep them out of state at
  the cost of running another controller.
- **Database connections.** A db.t4g.micro allows about 80 connections. Each
  service's pool is capped (`DB_MAX_CONNS`: ticket-service 20, user and event
  services 5 each, worker 3), about a third of that, leaving room for a rolling
  deploy to run old and new pods side by side.
- **TLS to Postgres.** `sslmode=require` in the connection URL; no code change.
- **Rollouts.** On SIGTERM a service fails its readiness probe, keeps serving
  for `SHUTDOWN_DRAIN_DELAY` while the load balancer and kube-proxy stop sending
  it traffic, then drains in-flight requests. ticket-service also stops its
  outbox relay cleanly. See `services/pkg/httpx/serve.go`.
- **Load balancer permissions.** The controller gets its IAM role through EKS
  Pod Identity, bound to its own service account, so no other pod or node has
  those permissions.

## Not done here

- **HTTPS.** Needs a domain name for an ACM certificate. The annotations to add
  are in `k8s/ingress.yaml`.
- **Autoscaling.** Fixed at two nodes and one replica each, which is enough for
  the load test and keeps the bill predictable.
- **Kafka durability.** The broker stores data in an `emptyDir`; a pod restart
  loses topics, which the services recreate, and the outbox resends anything
  unpublished.
- **CI deploys.** Deploys run from a laptop with `make`. Wiring GitHub Actions to
  AWS would mean an OIDC role, and a cluster that only exists during a session
  has little to deploy to.
