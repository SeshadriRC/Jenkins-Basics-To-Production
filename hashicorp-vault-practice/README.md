# HashiCorp Vault + Jenkins Practice Labs (Basics to Production)

This folder builds on the baseline integration in [hashicorp-vault-integration](../hashicorp-vault-integration/README.md) with **6 progressive, hands-on labs**—starting from basic multi-environment KV secrets and working up to rotation, hardening, Transit encryption, audit logging, and dynamic credentials.

> **Prerequisite:** You already have a working TLS-enabled Vault server trusted by Jenkins's JVM `cacerts`, AppRole enabled, and a passing `withVault` pipeline.

---

## Learning Roadmap

| Lab | Level | Topic | Key Skills Practiced | Folder |
|---|---|---|---|---|
| **Lab 01** | Basics | Multi-Environment KV v2 & Policy Isolation | Parameterized builds (`ENV`), separate `dev`/`prod` policies, testing `403` isolation, optional keys (`isRequired: false`) | [01-kv-multi-env](01-kv-multi-env/) |
| **Lab 02** | Basics | Secret Versioning, Rollback & `secret_id` Rotation | `vault kv put` versions, `vault kv metadata`, `vault kv rollback`, zero-downtime `secret_id` rotation | [02-secret-versioning-and-rotation](02-secret-versioning-and-rotation/) |
| **Lab 03** | Intermediate | AppRole Hardening & Global Plugin Config | CIDR binding (`secret_id_bound_cidrs`), finite TTLs, response wrapping (`-wrap-ttl`), global `withVault` config | [03-approle-hardening](03-approle-hardening/) |
| **Lab 04** | Intermediate | Safe Secret Injection into Apps & Config Files | Passing env vars to Python, `umask 077` temporary files, `post { always }` cleanup, avoiding log leaks | [04-app-config-injection](04-app-config-injection/) |
| **Lab 05** | Intermediate+ | Vault Transit ("Encryption as a Service") | Encrypt/decrypt data via Vault API without ever exposing encryption keys to Jenkins | [05-transit-encryption](05-transit-encryption/) |
| **Lab 06** | Production | Audit Logging & Dynamic Short-Lived Credentials | Enabling Vault file audit logs, inspecting HMAC-hashed events, short-lived AWS STS credentials | [06-audit-and-dynamic-secrets](06-audit-and-dynamic-secrets/) |

---

## Lab 01: Multi-Environment KV v2 & Policy Isolation (`dev` vs `prod`)

**Goal:** Ensure a `dev` Jenkins job can never read `prod` secrets, even if someone changes the path in a `Jenkinsfile`.

### 1. Setup on the Vault Server

```bash
# 1. Create separate secrets for dev and prod
vault kv put secret/jenkins/dev/app \
  DB_HOST="dev-db.internal" \
  DB_USER="dev_user" \
  DB_PASS="dev-secret-123" \
  FEATURE_FLAG="true"

vault kv put secret/jenkins/prod/app \
  DB_HOST="prod-db.internal" \
  DB_USER="prod_user" \
  DB_PASS="prod-super-secret-999"

# 2. Write two isolated policies (files are in 01-kv-multi-env/)
vault policy write jenkins-dev-policy dev-policy.hcl
vault policy write jenkins-prod-policy prod-policy.hcl

# 3. Create two separate AppRoles
vault write auth/approle/role/jenkins-dev-role \
  token_policies="jenkins-dev-policy" token_ttl=30m token_max_ttl=1h secret_id_ttl=0

vault write auth/approle/role/jenkins-prod-role \
  token_policies="jenkins-prod-policy" token_ttl=15m token_max_ttl=30m secret_id_ttl=0

# 4. Fetch role_id and secret_id for both roles
vault read auth/approle/role/jenkins-dev-role/role-id
vault write -f auth/approle/role/jenkins-dev-role/secret-id

vault read auth/approle/role/jenkins-prod-role/role-id
vault write -f auth/approle/role/jenkins-prod-role/secret-id
```

### 2. Setup in Jenkins

1. Create two **Vault App Role Credential** entries in **Manage Jenkins → Credentials**:
   - `vault-approle-dev`
   - `vault-approle-prod`
2. Create a Pipeline job using [01-kv-multi-env/Jenkinsfile](01-kv-multi-env/Jenkinsfile) (replace `<VAULT_IP>` with your Vault server IP).
3. Run **Build with Parameters** twice: once with `ENV=dev` and once with `ENV=prod`.

### 3. Practice Check (Break It on Purpose!)

- Temporarily hardcode `vaultCredentialId: 'vault-approle-dev'` while selecting `ENV=prod`.
- **Expected result:** Vault rejects the request with `403 permission denied`. This proves Vault policies enforce isolation server-side, not just in Groovy logic.
- Also notice `FEATURE_FLAG` has `isRequired: false` in `prod` (where it was omitted), so the pipeline succeeds with `not-set` instead of failing.

---

## Lab 02: Secret Versioning, Rollback & `secret_id` Rotation

**Goal:** Practice updating secrets safely, recovering from a bad secret change using KV v2 history, and rotating Jenkins's AppRole `secret_id` with zero pipeline changes.

### Part A: KV v2 Versioning & Rollback

1. On the Vault server, write **version 1** and then **version 2** of `secret/jenkins/app`:
   ```bash
   vault kv put secret/jenkins/app API_KEY="key-v1-good" RELEASE_TAG="v1.0.0"
   vault kv put secret/jenkins/app API_KEY="broken-typo-value" RELEASE_TAG="v1.0.1-bad"

   # Inspect version history
   vault kv metadata get secret/jenkins/app
   vault kv get -version=1 secret/jenkins/app
   ```
2. Run [02-secret-versioning-and-rotation/Jenkinsfile](02-secret-versioning-and-rotation/Jenkinsfile) — Jenkins fetches the latest version (`v1.0.1-bad`).
3. Roll back to version 1 on the Vault server (note: rollback creates **version 3** with version 1's data):
   ```bash
   vault kv rollback -version=1 secret/jenkins/app
   vault kv metadata get secret/jenkins/app
   ```
4. Re-run the Jenkins pipeline — verify `RELEASE_TAG=v1.0.0` is active again without touching Jenkins.

### Part B: Rotating AppRole `secret_id`

1. Generate a new `secret_id` on the Vault server:
   ```bash
   vault write -f auth/approle/role/jenkins-role/secret-id
   ```
2. In Jenkins → **Manage Jenkins → Credentials → `vault-approle` → Update**, paste the new **Secret ID** and save.
3. Re-run the pipeline to confirm it passes, then destroy the old `secret_id` accessor on Vault:
   ```bash
   vault list auth/approle/role/jenkins-role/secret-id
   vault write auth/approle/role/jenkins-role/secret-id-accessor/destroy secret_id_accessor="<OLD_ACCESSOR>"
   ```

---

## Lab 03: AppRole Hardening & Global Plugin Configuration

**Goal:** Lock down AppRole credentials so a leaked `role_id` + `secret_id` cannot be used from an unknown machine, and simplify `Jenkinsfile`s using Global Vault Config.

### 1. Harden the AppRole on Vault

Bind the role to your Jenkins server's IP (`<JENKINS_PUBLIC_OR_PRIVATE_IP>/32`) and enforce finite TTLs:

```bash
vault write auth/approle/role/jenkins-hardened-role \
  token_policies="jenkins-policy" \
  token_ttl=10m \
  token_max_ttl=30m \
  secret_id_ttl=24h \
  secret_id_bound_cidrs="<JENKINS_IP>/32" \
  token_bound_cidrs="<JENKINS_IP>/32"
```

### 2. Try Response Wrapping (Secure Delivery of `secret_id`)

Instead of printing `secret_id` directly in plain text across terminals, generate a single-use **wrapping token** valid for 120 seconds:

```bash
# On Vault server (outputs a single-use wrapping_token):
vault write -wrap-ttl=120s -f auth/approle/role/jenkins-hardened-role/secret-id

# Unwrap once on the destination/admin machine before saving into Jenkins:
VAULT_TOKEN="<WRAPPING_TOKEN>" vault unwrap
```

If an attacker uses the wrapping token first, your unwrap fails immediately — alerting you that the `secret_id` was intercepted.

### 3. Simplify Pipelines via Global Configuration

1. In Jenkins → **Manage Jenkins → System → Vault Plugin**, set:
   - **Vault URL:** `https://<VAULT_IP>:8200`
   - **Vault Credential:** `vault-approle` (or your hardened AppRole)
   - **Engine Version:** `2`
2. Run [03-approle-hardening/Jenkinsfile](03-approle-hardening/Jenkinsfile) — notice it passes only `vaultSecrets` to `withVault` without duplicating `configuration` in every repo.

---

## Lab 04: Safe Secret Injection into Apps & Config Files

**Goal:** Use Vault secrets inside a real Python script ([04-app-config-injection/app.py](04-app-config-injection/app.py)) and learn what **never** to do with secrets in CI/CD.

1. Run [04-app-config-injection/Jenkinsfile](04-app-config-injection/Jenkinsfile) (replace `<VAULT_IP>`).
2. Observe two patterns in the pipeline:
   - **Preferred:** Reading `DB_USER` / `DB_PASS` directly from process environment variables inside `app.py`.
   - **When an app requires a `.env` file:** Using `umask 077` before writing `.env.runtime`, and deleting it unconditionally in `post { always { sh 'rm -f .env.runtime' } }`.

### Common Pitfalls to Test & Avoid

- **Never transform a secret and `echo` it:** Jenkins automatically masks exact values of `$DB_PASS`, **not** base64-encoded, reversed, or URL-encoded copies of it.
- **Never `archiveArtifacts` on directories containing `.env.runtime`:** Artifacts are stored on the Jenkins controller and downloadable by anyone with job read access.

---

## Lab 05: Vault Transit ("Encryption as a Service")

**Goal:** Encrypt and decrypt sensitive build data via Vault's `transit` engine so Jenkins never stores or sees the AES encryption key.

### 1. Enable Transit on the Vault Server

```bash
vault secrets enable transit
vault write -f transit/keys/jenkins-key

vault policy write jenkins-transit-policy 05-transit-encryption/transit-policy.hcl

vault write auth/approle/role/jenkins-transit-role \
  token_policies="jenkins-transit-policy" \
  token_ttl=10m \
  token_max_ttl=20m

vault read auth/approle/role/jenkins-transit-role/role-id
vault write -f auth/approle/role/jenkins-transit-role/secret-id
```

### 2. Configure Jenkins & Run

1. Make sure Ubuntu's OS truststore trusts your Vault Root CA (since this lab uses `curl` directly):
   ```bash
   sudo cp /tmp/vault-root-ca.crt /usr/local/share/ca-certificates/vault-root-ca.crt
   sudo update-ca-certificates
   ```
2. Add two **Secret text** credentials in Jenkins:
   - `vault-role-id`
   - `vault-secret-id`
3. Run [05-transit-encryption/Jenkinsfile](05-transit-encryption/Jenkinsfile) (replace `<VAULT_IP>`).
4. Inspect the console log: you will see ciphertext starting with `vault:v1:...` — completely safe to store in Git or S3 because only Vault can decrypt it.

---

## Lab 06: Audit Logging & Dynamic Short-Lived Credentials

**Goal:** Move from static passwords to **short-lived dynamic credentials** and turn on Vault **audit logs** for visibility.

### Part A: Enable Audit Logging on the Vault Server

```bash
sudo mkdir -p /var/log/vault
sudo chown vault:vault /var/log/vault

vault audit enable file file_path=/var/log/vault/audit.log
```

Trigger any Jenkins build from Labs 01–05, then watch Vault's audit trail in real time on the Vault server:

```bash
sudo tail -f /var/log/vault/audit.log | python3 -m json.tool
```

Notice Vault automatically HMAC-hashes sensitive fields (like `client_token` and secret values) while recording *who* (`approle`, `role_name`), *what path*, *source IP*, and *when* every secret was accessed.

### Part B: Dynamic AWS STS Credentials (Concept & Template)

In production, instead of storing long-lived IAM keys in KV v2, configure Vault's **AWS Secrets Engine** (`vault secrets enable aws`) with an STS role (`jenkins-deploy`). Every time [06-audit-and-dynamic-secrets/Jenkinsfile](06-audit-and-dynamic-secrets/Jenkinsfile) runs:

1. Vault calls AWS STS and creates fresh `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_SESSION_TOKEN` scoped to that build.
2. When the build finishes (or the TTL expires), those credentials automatically expire and become useless.

*(You can apply the exact same pattern to PostgreSQL/MySQL with `vault secrets enable database` so every Jenkins build gets a temporary DB username/password that Vault drops automatically after the lease expires.)*
