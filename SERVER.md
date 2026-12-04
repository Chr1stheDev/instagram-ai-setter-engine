# AI Setter: server documentation

Status: 14 Oct 2026.

## 1. Server

| Item | Value |
|---|---|
| Provider | Hetzner Cloud, the client's account |
| Name | setter-prod-1 |
| Type | CX33 (shared x86, 4 vCPU, 8 GB RAM, 80 GB disk) |
| Location | Nuremberg, Germany (network zone eu-central) |
| OS | Ubuntu 24.04 LTS |
| IPv4 | 203.0.113.10 |
| IPv6 | 2001:db8::1 |
| Backups | Hetzner automatic backups ON (daily, 7 kept, older ones roll over) |
| Monthly cost | EUR 12.59 excl. VAT (server 9.99 + backups 2.00 + IPv4 0.60) |

Why this choice: EU location and backups are client requirements. 4 vCPU and 8 GB give n8n and Postgres comfortable headroom for the pilot; the type can be rescaled in the Hetzner Console later without reinstalling.

## 2. Network and security

1. Hetzner firewall "setter-fw" attached to the server. Inbound: TCP 22 (SSH), TCP 80, TCP 443, ICMP (ping). Everything else is blocked. Outbound: open.
2. SSH: key login only. Passwords are disabled in /etc/ssh/sshd_config.d/00-hardening.conf.
3. fail2ban: jail "sshd" in /etc/fail2ban/jail.local (5 failed attempts = 1 hour ban).
4. Automatic security updates: unattended-upgrades, configured in /etc/apt/apt.conf.d/20auto-upgrades. Automatic reboots are off, so kernel updates need a manual reboot now and then.
5. HTTPS: Caddy listens on ports 80 and 443 for setter.example.com and gets its certificate from Let's Encrypt automatically (renewal is automatic too). It forwards to n8n inside the Docker network. DNS: A record "setter" in the GoDaddy zone of example.com, pointing to 203.0.113.10.
6. n8n itself listens on 127.0.0.1:5678 only, so it is reachable from outside only through Caddy. Postgres has no published port at all.
7. The n8n login page is on the internet, so the owner account uses two-factor login.

## 3. Access

1. SSH (developer's Mac): `ssh setter` (alias in ~/.ssh/config, key ~/.ssh/setter, user root).
2. n8n editor: https://setter.example.com (login plus two-factor code).
3. n8n owner account: owner@example.com. Agreed with the client: it moves to a client email address at the milestone 1 handover.
4. To give another developer access: add their public SSH key to /root/.ssh/authorized_keys.

## 4. Application layout

Everything lives in /opt/setter:

| Path | Purpose |
|---|---|
| docker-compose.yml | Postgres 17 (alpine), n8n 2.41.3 and Caddy 2, project name "setter" |
| Caddyfile | HTTPS for setter.example.com, forwards to n8n |
| .env | Secrets and settings, chmod 600 (see section 5) |
| sql/00_n8n_database.sql | Creates the separate database "n8n" on first start |
| sql/schema.sql | Trial schema (tables and ig_ functions), without test coaches |
| sql/002_dashboard.sql | Coach per environment with her own key, connection state, conversation state, lead profiles, first endpoint functions |
| sql/003_api_dispatch.sql | api_call: the single entry point for all dashboard endpoints |
| sql/004_m1_lock.sql | Lock: no automatic replies until milestone 2 (see section 7) |
| sql/005_detail_update.sql | Conversation detail and update endpoints, newer version of api_call |
| sql/006_reply.sql | Reply endpoint: reply_requests table, text split, api_reply_prepare and api_reply_finish, newest api_call |
| n8n/ | Mounted in the n8n container as /files. Holds the workflow files that were imported |

The SQL files are loaded in the order of their numbers and are all safe to load again.

Databases (same Postgres, user "setter"): "setter" holds the product data (coaches, conversations, messages, leads, batches, reply_requests, ignored_events), "n8n" holds n8n's own data.

Docker volumes: setter_pgdata (database files), setter_n8n_data (n8n settings), setter_caddy_data (certificates), setter_caddy_config.

Workflows in n8n (all published):

| Workflow | Id | What it does |
|---|---|---|
| AI Setter Intake (Instagram) | igSetterIntake01 | Webhook /webhook/instagram: Meta's handshake, signature check, stores every message |
| Send sub-workflow | igSetterSend0001 | The only place that sends to Instagram. Not reached while the lock of section 7 is on |
| AI Setter Dashboard API | igSetterApi00001 | Webhooks /webhook/api/v1/...: checks the app key, calls api_call in Postgres, returns its answer. The reply route also sends to Instagram (one HTTP call per message part) and then calls api_reply_finish |

The dashboard API keeps all logic in Postgres functions (api_...). Adding an endpoint means one webhook node in the workflow plus one line in api_call. The endpoints are described in BUBBLE-API.md.

Settings worth knowing:
1. n8n execution data is pruned after 720 hours (30 days), matching the agreed log retention.
2. Container logs are capped at 5 files of 10 MB per service.
3. N8N_BLOCK_ENV_ACCESS_IN_NODE=false and NODE_FUNCTION_ALLOW_BUILTIN=crypto are needed by the workflows (key and signature checks).
4. After importing or publishing a workflow with the n8n command line, n8n has to be restarted before the change is live.
5. The dashboard API workflow does not keep the data of successful runs (setting "Save successful executions: none"), because a reply run carries the coach's access token. Failed runs are kept for 30 days like the others. The outcome of every reply is in the reply_requests table anyway.

## 5. Secrets

All secrets live in /opt/setter/.env on the server and nowhere else. The file is readable by root only.

| Name | What it is | Where it comes from |
|---|---|---|
| POSTGRES_PASSWORD | Database password | Generated on the server |
| N8N_ENCRYPTION_KEY | Encrypts the credentials stored in n8n. If it is lost, they cannot be recovered | Generated on the server |
| SETTER_API_KEY | App key that Bubble sends with every dashboard API call | Generated on the server |
| META_APP_ID, INSTAGRAM_APP_ID | The two ids of the client's Meta app (not secret) | Meta App Dashboard |
| META_APP_SECRET, INSTAGRAM_APP_SECRET | The two secrets of the Meta app. Incoming events signed with either one are accepted | Meta App Dashboard, sent through a one-time link, stored with save_meta_secrets.sh |
| META_VERIFY_TOKEN | Token for Meta's webhook handshake | Generated on the server |

1. Everything in .env is included in the Hetzner server backups.
2. The Meta secrets can be reset in the Meta App Dashboard at any time. After a reset, run save_meta_secrets.sh again and restart n8n with `docker compose up -d`.
3. Planned before the pilot coach goes live: reset both Meta secrets once, so the final ones have only ever existed on the server.
4. The access token of the test account is stored in the coaches table as plain text for now. Encryption of coach tokens at rest is built together with the Connect Instagram flow, before any real coach connects.

## 6. Operations (server Terminal, in /opt/setter)

| Task | Command |
|---|---|
| Status | `docker compose ps` |
| Health | `curl -s -o /dev/null -w '%{http_code}\n' https://setter.example.com/healthz` (expect 200) |
| Logs | `docker compose logs --tail 100 n8n` (or `caddy`, `postgres`) |
| Restart n8n | `docker compose restart n8n` |
| Start or apply compose changes | `docker compose up -d` |
| Load an SQL file (safe to repeat) | `docker compose exec -T postgres psql -q -U setter -d setter -v ON_ERROR_STOP=1 < sql/FILE.sql` |
| Database shell | `docker compose exec postgres psql -U setter -d setter` |
| fail2ban status | `fail2ban-client status sshd` |

Scripts in the project folder (run from the Mac, each one checks its own result and is safe to run again):

| Script | What it does |
|---|---|
| install_api.sh | First three dashboard endpoints, API key, Postgres credential in n8n |
| save_meta_secrets.sh | Asks for the two Meta secrets and writes them into .env |
| install_intake.sh | Instagram webhook intake and the automatic-reply lock |
| install_endpoints_2.sh | Conversation detail and update endpoints |
| connect_test_account.sh | Connects the test Instagram account with a token from the Meta dashboard. `check` as argument shows its status |
| install_reply.sh | Reply endpoint (dashboard to Instagram), with self test that sends nothing |
| reply_test.sh | Sends one real test reply from demo.account to the lead who wrote most recently |

## 7. Safety lock: no automatic replies until milestone 2

The trial workflow answered a lead by echoing the lead's own text. That must never reach a real lead, and the AI setter only arrives in milestone 2. Until then a database trigger (m1_setter_lock on the coaches table, from sql/004_m1_lock.sql) keeps every coach paused. Incoming messages are received, verified, stored and shown in the dashboard. The wait, claim and send path is never entered.

Milestone 2 removes the lock with `DROP TRIGGER m1_setter_lock ON coaches;` once the AI writer and the checks are in place.

## 8. Not done yet

1. Meta app: the login redirect for the Connect Instagram button (guide part 3). Webhooks and the published app are done: messages to the connected test account demo.account arrive (confirmed 12 Oct), the app has to be Published for that.
2. Connect Instagram flow, with coach tokens encrypted at rest, token refresh, disconnect, and Meta's deauthorize and data deletion callbacks.
3. Replies are sent as plain messages. Instagram's Human Agent tag (7 day window for typed replies) is added once Meta approves it in App Review; until then the window is 24 hours after the lead's last message.
4. Live update ping to Bubble, lead profile fetch. The old trial send sub-workflow (igSetterSend0001) is kept for the AI replies of milestone 2 and is not used by the dashboard reply.
5. Retention cleanup job, monitoring and alerts (later milestones).
