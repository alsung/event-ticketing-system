.PHONY: build up up-debug down clean logs ps migrate seed smoke reset go-build go-test go-test-db tidy deps-check load load-idem load-capacity use-fake-payments use-real-payments aws-bootstrap aws-init aws-up aws-deploy aws-url aws-seed aws-load aws-down aws-status

DB_URL ?= postgres://admin:password@localhost:5433/event_ticketing?sslmode=disable

## build: build all service images
build:
	docker compose build

## up: start the full stack (Postgres, migrations, four services)
up:
	docker compose up -d --build

## up-debug: same, but republish the internal service ports on 8081-8083
up-debug:
	docker compose -f docker-compose.yml -f docker-compose.debug.yml up -d --build

## down: stop all services, preserving the database volume
down:
	docker compose down

## clean: stop all services and delete the database volume
clean:
	docker compose down -v

## logs: tail logs from all services
logs:
	docker compose logs -f

## ps: show service status
ps:
	docker compose ps

## migrate: re-run migrations (they also run automatically on `up`)
migrate:
	docker compose run --rm migrate

## seed: reset event/ticket data to a known fixture (1 event, 50 tickets)
seed:
	docker compose exec -T postgres psql -v ON_ERROR_STOP=1 -U admin -d event_ticketing < scripts/seed.sql

## smoke: end-to-end check of the full user journey through the gateway
smoke:
	./tests/smoke/smoke.sh

## use-fake-payments: restart ticket-service with the fake payment provider
## Load scenarios need this: hundreds of real Stripe calls would be slow,
## rate-limited, and would measure Stripe rather than this system.
use-fake-payments:
	docker compose -f docker-compose.yml -f docker-compose.load.yml up -d ticket-service
	@until curl -sSf -o /dev/null http://localhost:8000/health 2>/dev/null; do sleep 2; done

## use-real-payments: restart ticket-service with STRIPE_SECRET_KEY from .env
use-real-payments:
	docker compose up -d ticket-service
	@until curl -sSf -o /dev/null http://localhost:8000/health 2>/dev/null; do sleep 2; done

## load: reseed, race 100 VUs for 50 tickets, then verify the database state
## Runs k6 in Docker so no local install is needed.
load: use-fake-payments seed
	docker run --rm -i -v "$(PWD)/tests/load:/scripts:ro" \
		-e GATEWAY=http://host.docker.internal:8000 \
		--add-host=host.docker.internal:host-gateway \
		grafana/k6:latest run /scripts/purchase_contention.js
	./tests/load/verify.sh

## load-idem: fire many concurrent purchases sharing one idempotency key
load-idem: use-fake-payments seed
	docker run --rm -i -v "$(PWD)/tests/load:/scripts:ro" \
		-e GATEWAY=http://host.docker.internal:8000 \
		--add-host=host.docker.internal:host-gateway \
		grafana/k6:latest run /scripts/idempotency.js

## load-capacity: ramp arrival rate to find where latency degrades
load-capacity: use-fake-payments seed
	docker run --rm -i -v "$(PWD)/tests/load:/scripts:ro" \
		-e GATEWAY=http://host.docker.internal:8000 \
		--add-host=host.docker.internal:host-gateway \
		grafana/k6:latest run /scripts/capacity.js

## reset: tear everything down and rebuild from scratch, seeded and verified
reset: clean up
	@echo "waiting for services to settle..."
	@sleep 5
	@$(MAKE) seed
	@$(MAKE) smoke

# --- Go workspace -----------------------------------------------------------
# The workspace root is not itself a module, so a bare ./... does not resolve.
# Every target below names the modules explicitly.
GO_MODULES := ./pkg/... ./api-gateway/... ./user-service/... ./event-service/... ./ticket-service/...

## go-build: compile every module
go-build:
	cd services && go build $(GO_MODULES)

## go-test: test every module
go-test:
	cd services && go test $(GO_MODULES)

## go-test-db: also run the store integration tests against the running Postgres
go-test-db:
	cd services && TEST_DATABASE_URL="$(DB_URL)" go test $(GO_MODULES)

## tidy: run go mod tidy in each module
tidy:
	@for m in pkg api-gateway user-service event-service ticket-service; do \
		echo "tidy $$m"; (cd services/$$m && go mod tidy) || exit 1; \
	done

## deps-check: fail if a shared dependency is pinned to different versions
deps-check:
	@echo "checking shared dependency versions agree across modules..."
	@fail=0; for dep in github.com/jackc/pgx/v5 github.com/golang-jwt/jwt/v5 github.com/google/uuid golang.org/x/crypto; do \
		vers=$$(grep -h "$$dep " services/*/go.mod | grep -v "^\s*//" | awk -v d="$$dep" '{for(i=1;i<=NF;i++) if($$i==d) print $$(i+1)}' | sort -u); \
		count=$$(echo "$$vers" | grep -c .); \
		if [ "$$count" -gt 1 ]; then \
			echo "  MISMATCH $$dep: $$(echo $$vers | tr '\n' ' ')"; fail=1; \
		else \
			[ -n "$$vers" ] && echo "  ok $$dep $$vers"; \
		fi; \
	done; \
	if [ "$$fail" = 1 ]; then echo "shared dependencies diverge"; exit 1; fi

# --- AWS (EKS + RDS, on demand) ---------------------------------------------
# The cloud stack is meant to exist only while you are using it: `make aws-up`
# before a demo or load test, `make aws-down` after. See infra/README.md.
# Needs the AWS CLI (signed in), Terraform 1.10+ and kubectl.

AWS_REGION   ?= us-east-1
TF_BOOTSTRAP := infra/terraform/bootstrap
TF_CLUSTER   := infra/terraform/cluster
K8S_NS       := eventmaster
# Images are pushed by .github/workflows/images.yml, tagged with the commit
# SHA. Deploy a specific commit with IMAGE_TAG=<full sha>.
IMAGE_TAG    ?= latest

## aws-bootstrap: one time per account: state bucket and budget alert (ALERT_EMAIL=you@example.com)
aws-bootstrap:
	@test -n "$(ALERT_EMAIL)" || (echo "usage: make aws-bootstrap ALERT_EMAIL=you@example.com"; exit 1)
	terraform -chdir=$(TF_BOOTSTRAP) init
	terraform -chdir=$(TF_BOOTSTRAP) apply -var "alert_email=$(ALERT_EMAIL)" -var "region=$(AWS_REGION)"

## aws-init: point the cluster stack at its state bucket
aws-init:
	terraform -chdir=$(TF_CLUSTER) init -reconfigure \
		-backend-config="bucket=eventmaster-tfstate-$$(aws sts get-caller-identity --query Account --output text)"

## aws-up: create the cluster and database, then deploy the app (about 20 minutes)
aws-up: aws-init
	terraform -chdir=$(TF_CLUSTER) apply -var "region=$(AWS_REGION)"
	aws eks update-kubeconfig --region $(AWS_REGION) --name eventmaster
	@$(MAKE) aws-deploy

## aws-deploy: apply the Kubernetes manifests and wait for everything to be ready
aws-deploy:
	@# A Job's pod template is immutable, so the previous migration run goes first.
	kubectl -n $(K8S_NS) delete job migrate --ignore-not-found
	kubectl kustomize infra/k8s \
		| sed -E 's#(ghcr\.io/[^/]+/eventmaster-[a-z-]+):latest#\1:$(IMAGE_TAG)#' \
		| kubectl apply -f -
	kubectl -n $(K8S_NS) wait --for=condition=complete job/migrate --timeout=5m
	kubectl -n $(K8S_NS) rollout status statefulset/kafka --timeout=5m
	@for d in user-service event-service ticket-service notification-worker api-gateway frontend; do \
		kubectl -n $(K8S_NS) rollout status deployment/$$d --timeout=5m || exit 1; \
	done
	@$(MAKE) --no-print-directory aws-url

## aws-url: print the app's address (the load balancer can take a few minutes to answer)
aws-url:
	@host=$$(kubectl -n $(K8S_NS) get ingress eventmaster -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
	if [ -z "$$host" ]; then echo "load balancer not provisioned yet; rerun make aws-url in a minute"; \
	else echo "app: http://$$host"; echo "api: http://$$host/api"; fi

## aws-seed: load scripts/seed.sql into RDS (1 event, 50 tickets, demo logins)
aws-seed:
	kubectl -n $(K8S_NS) run seed --rm -i --restart=Never --image=postgres:15-alpine \
		--overrides='{"spec":{"containers":[{"name":"seed","image":"postgres:15-alpine","stdin":true,"stdinOnce":true,"command":["sh","-c","psql \"$$DATABASE_URL\" -v ON_ERROR_STOP=1"],"envFrom":[{"secretRef":{"name":"eventmaster"}}]}]}}' \
		< scripts/seed.sql

## aws-load: reseed, then run the 100-VU contention test against the load balancer
aws-load: aws-seed
	@host=$$(kubectl -n $(K8S_NS) get ingress eventmaster -o jsonpath='{.status.loadBalancer.ingress[0].hostname}'); \
	test -n "$$host" || (echo "no load balancer address yet"; exit 1); \
	docker run --rm -i -v "$(PWD)/tests/load:/scripts:ro" -e GATEWAY=http://$$host/api \
		grafana/k6:latest run /scripts/purchase_contention.js

## aws-down: delete the load balancer, then destroy everything Terraform created
aws-down: aws-init
	@# The load balancer was created by a controller in the cluster, not by
	@# Terraform, so Terraform cannot delete it. Deleting the Ingress makes the
	@# controller remove it, and --wait holds until it is gone. Left behind, it
	@# would keep billing and block the VPC from being deleted.
	-kubectl -n $(K8S_NS) delete ingress eventmaster --ignore-not-found --wait --timeout=5m
	terraform -chdir=$(TF_CLUSTER) destroy -var "region=$(AWS_REGION)"
	@$(MAKE) --no-print-directory aws-status

## aws-status: list anything from this project that is still running (and billing)
aws-status:
	@echo "EKS clusters:";   aws eks list-clusters --region $(AWS_REGION) --query 'clusters' --output text
	@echo "RDS instances:";  aws rds describe-db-instances --region $(AWS_REGION) --query 'DBInstances[].DBInstanceIdentifier' --output text
	@echo "Load balancers:"; aws elbv2 describe-load-balancers --region $(AWS_REGION) --query 'LoadBalancers[].LoadBalancerName' --output text
	@echo "EC2 instances:";  aws ec2 describe-instances --region $(AWS_REGION) --filters Name=instance-state-name,Values=pending,running --query 'Reservations[].Instances[].InstanceId' --output text
	@echo "(empty lists mean nothing is billing by the hour)"
