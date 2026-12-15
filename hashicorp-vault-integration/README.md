# Integrating Jenkins with Remote HashiCorp Vault

This guide walks through integrating a **Jenkins server** with a **HashiCorp Vault server running on a separate host**, using **AppRole authentication** and the **HashiCorp Vault Jenkins plugin**.

---

## Architecture Overview

```text
+-----------------------------------+          TCP 8200 (HTTP/HTTPS)          +-----------------------------------+
|          Jenkins Server           | ----------------------------------------> |      HashiCorp Vault Server       |
|                                   |                                           |                                   |
|  - Jenkins Controller             |   1. Authenticate via AppRole             |  - KV v2 Secrets Engine           |
|  - Jenkins Agent                  |      (role_id + secret_id)                |  - Policy (jenkins-policy)        |
|  - HashiCorp Vault Plugin         |   2. Receive short-lived Vault Token      |  - AppRole Auth (jenkins-role)    |
|  - Jenkinsfile (withVault)        |   3. Fetch secrets at runtime             |                                   |
+-----------------------------------+ <---------------------------------------- +-----------------------------------+
```

Why **AppRole**?
- Avoids hardcoding long-lived root or user tokens inside Jenkins.
- Enforces least-privilege access via a dedicated Vault policy.
- Issues short-lived tokens per pipeline execution and masks secret values in Jenkins console output.

---

## Step 1: Check Vault Is Running & Verify Connectivity

### 1. Check on the Vault Server

Run these checks on the host where HashiCorp Vault is installed:

```bash
# 1. Check the systemd service (Linux package install)
sudo systemctl status vault

# 2. Check the running process and listening port (default: 8200)
pgrep -a vault
ss -tulpn | grep 8200

# 3. If running Vault in Docker
docker ps --filter name=vault

# 4. Check Vault operational status via CLI
export VAULT_ADDR="http://127.0.0.1:8200" # Use https:// if TLS is configured
vault status
```

> **Note:** Make sure your Vault config (`/etc/vault.d/vault.hcl`) binds the listener to `0.0.0.0:8200` (not only `127.0.0.1:8200`) if Jenkins or your browser accesses Vault over the network.

### 2. Check Remotely (Jenkins → Vault)

Vault listens on port **`8200`** by default. Ensure the Vault server's firewall / AWS Security Group allows inbound TCP `8200` from the Jenkins server's IP (and your browser IP if accessing the UI).

Test from the Jenkins host (and from inside the Jenkins controller/agent container if Jenkins runs in Docker):

```bash
# Use https:// (and -k for self-signed lab certs) if TLS is configured on Vault
curl -i -s http://<VAULT_IP>:8200/v1/sys/health
```

Interpret the `/v1/sys/health` HTTP status code and JSON body:

| HTTP Status | Meaning |
|---|---|
| **`200`** | Running, initialized, unsealed, and active (ready for use) |
| **`429`** | Running, unsealed, and standby node |
| **`501`** | Running, **not initialized** (`"initialized":false`) |
| **`503`** | Running, **sealed** (`"sealed":true`) |
| **Connection refused / timed out** | Vault service is stopped, listening only on `127.0.0.1`, or TCP `8200` is blocked by firewall/SG |

> **Docker Note:** If Jenkins runs in Docker (`jenkins-controller` / `jenkins-agent`), test `curl` from inside the container (`docker exec -it <container> curl -s http://<VAULT_IP>:8200/v1/sys/health`) to verify container-to-remote-host routing.

### Handling `"sealed": true` (Initialize & Unseal)

In real deployments, Vault **always starts sealed** after installation or any server/container restart (unless Auto-Unseal is configured). If `/v1/sys/health` returns `"sealed":true` (HTTP `503`), Jenkins cannot authenticate or read secrets until Vault is unsealed.

Check the exact state on the Vault server:

```bash
export VAULT_ADDR="http://127.0.0.1:8200" # Use https:// if TLS is configured
vault status
```

#### Case A: `"initialized": false` and `"sealed": true` (Vault not initialized yet)

Vault has never been initialized, so no unseal keys exist yet. Run `vault operator init` once on the Vault server:

```bash
vault operator init
```

This prints **5 Unseal Keys** and **1 Initial Root Token** (shown **only once**). Save them immediately in a secure location, then unseal Vault using Case B below.

#### Case B: `"initialized": true` and `"sealed": true` (Vault initialized, currently sealed)

Unseal Vault by providing the threshold number of unseal keys (default is **3 of 5**):

```bash
vault operator unseal <UNSEAL_KEY_1>
vault operator unseal <UNSEAL_KEY_2>
vault operator unseal <UNSEAL_KEY_3>
```

*(Alternatively, open `http://<VAULT_IP>:8200/ui` in your browser and enter the 3 keys, or call `curl -X PUT http://<VAULT_IP>:8200/v1/sys/unseal -d '{"key":"<UNSEAL_KEY>"}'` three times.)*

Verify Vault is now ready:

```bash
curl -s http://<VAULT_IP>:8200/v1/sys/health
# Expect HTTP 200 with "initialized":true and "sealed":false
```

#### Where to Check If You Don't See an `unseal_key`

Vault **does not store unseal keys on the server**, and **there is no CLI command or API to view existing unseal keys** after `vault operator init` completes. Check the following places:

1. **Check if Vault is actually uninitialized:** Run `curl -s http://<VAULT_IP>:8200/v1/sys/health` or `vault status`. If `"initialized":false`, run `vault operator init` to generate your keys for the first time.
2. **Saved init output files:** Check common directories on the Vault server (`~/`, `/root/`, `/etc/vault.d/`, `/opt/vault/`) for files or directories saved during setup (for example `~/.vault-keys/init.json`, `vault-init.json`, `init.txt`, `keys.txt`, or `cluster-keys.json`).
3. **Provisioning / container logs:** If Vault was started by a script, `cloud-init`, or container entrypoint, check `journalctl -u vault`, `docker logs <vault-container>`, or `/var/log/cloud-init-output.log`.
4. **Kubernetes / Helm setups:** Check whether an init script saved keys to a secret (e.g., `kubectl get secrets -n <vault-namespace>`).
5. **Password manager / teammate:** Ask whoever originally initialized the Vault server.
6. **Auto-Unseal configurations:** If your Vault config (`/etc/vault.d/vault.hcl`) has a `seal "..."` stanza (AWS KMS, Azure Key Vault, GCP Cloud KMS), Vault uses Recovery Keys and unseals automatically. If it stays `"sealed":true`, inspect `journalctl -u vault` or `docker logs <vault-container>` for KMS permission or network errors.

#### If Unseal Keys Are Permanently Lost (Lab / Fresh Setup Reset)

You cannot unseal or rekey a sealed Vault without the unseal keys (even with a root token). If this is a **lab or fresh environment** with no secrets you need to keep, reset Vault's storage and re-initialize:

1. Locate the storage path in `/etc/vault.d/vault.hcl` (look for `storage "file" { path = "..." }` or `storage "raft" { path = "..." }`), or inspect the Docker volume (`docker inspect <vault-container>`).
2. Stop Vault: `sudo systemctl stop vault` (or `docker stop <vault-container>`).
3. Wipe the storage directory (for example `sudo rm -rf /opt/vault/data/*`). **Warning:** This permanently deletes all existing secrets, policies, and AppRoles in Vault.
4. Start Vault again: `sudo systemctl start vault` (or `docker start <vault-container>`).
5. Run `vault operator init`, **save the new unseal keys and root token**, and unseal Vault with `vault operator unseal` (3 keys).

#### Where to Find (or Regenerate) the Root Token

Once Vault is unsealed (`"sealed":false`), check these locations on the Vault server for your root token:

1. **Saved init keys file:** Look in the same file/directory where you found the unseal keys (e.g., `~/.vault-keys/init.json`) for `Initial Root Token:` or `"root_token"`:
   ```bash
   # If saved as JSON (e.g., ~/.vault-keys/init.json):
   python3 -c 'import json; print(json.load(open("/home/ubuntu/.vault-keys/init.json"))["root_token"])'
   # Or if saved as plain text:
   grep -iE 'root|token' ~/.vault-keys*
   ```
   Validate the token against Vault (add `VAULT_SKIP_VERIFY=true` if using a self-signed TLS cert in a lab):
   ```bash
   export VAULT_ADDR="https://127.0.0.1:8200" # use http:// if TLS is disabled
   export VAULT_SKIP_VERIFY=true
   export VAULT_TOKEN="<ROOT_TOKEN>"
   vault token lookup
   ```
2. **Existing Vault CLI session:** Check if a token is already cached in `~/.vault-token` or `$VAULT_TOKEN`:
   ```bash
   cat ~/.vault-token 2>/dev/null || echo "No ~/.vault-token"
   ```
3. **Generate a new Root Token (if lost, while Vault is unsealed):** As long as Vault is unsealed and you have the threshold number of unseal keys, you can create a new root token:
   ```bash
   export VAULT_ADDR="https://127.0.0.1:8200" # use http:// if TLS is disabled
   # Add VAULT_SKIP_VERIFY=true if using a self-signed cert in a lab

   # 1. Start generation (note the printed OTP and Nonce)
   vault operator generate-root -init

   # 2. Enter your unseal key(s) when prompted (note the Encoded Token)
   vault operator generate-root -nonce="<NONCE>"

   # 3. Decode the new root token
   vault operator generate-root -decode="<ENCODED_TOKEN>" -otp="<OTP>"
   ```
   Verify it with `VAULT_TOKEN="<ROOT_TOKEN>" vault token lookup` before proceeding to Step 2.

---

## How to Log In to the HashiCorp Vault UI

### 1. Enable the Vault Web UI (Server Config)

Confirm `ui = true` is set in `/etc/vault.d/vault.hcl` on the Vault server:

```hcl
ui = true

listener "tcp" {
  address     = "0.0.0.0:8200"
  tls_disable = 1 # Set to 0 and configure tls_cert_file / tls_key_file for HTTPS
}
```

If you added `ui = true`, restart Vault and unseal it again:

```bash
sudo systemctl restart vault
```

Ensure inbound **TCP `8200`** is allowed from your browser's IP in the server firewall / AWS Security Group.

### 2. Open the UI and Unseal (If Prompted)

1. Open your browser and navigate to:
   - `http://<VAULT_IP>:8200/ui` (or `https://<VAULT_IP>:8200/ui` if TLS is enabled; accept the self-signed certificate warning in lab setups).
2. If Vault is **sealed**, the UI automatically opens the **Unseal Vault** screen — enter your threshold unseal keys (default **3 of 5**) one by one until Vault unseals.

### 3. Sign In to the Vault UI

On the **Sign in to Vault** screen, choose an authentication method:

- **Token (Recommended for initial admin setup):**
  1. Select **Method:** `Token`.
  2. Paste your **Root Token** (or an admin/user token) into the **Token** field. *(See [Where to Find (or Regenerate) the Root Token](#where-to-find-or-regenerate-the-root-token) if you don't have it.)*
  3. Click **Sign In**.
- **Username & Password (`userpass` — optional for daily human access):**
  If you prefer not to use the root token in the browser, enable `userpass` from the Vault CLI first:
  ```bash
  vault auth enable userpass
  vault write auth/userpass/users/admin password="<STRONG_PASSWORD>" policies="default"
  ```
  Then select **Method:** `Username` in the UI, enter your username and password, and click **Sign In**.
- **Other Methods (OIDC / LDAP / Okta):**
  Select the configured method from the **Method** dropdown (AppRole is intended for automation like Jenkins rather than interactive browser logins).

---

## Step 2: Configure the Remote HashiCorp Vault Server

Run the following commands on your **Vault server** (authenticated with an admin/root token):

### 1. Enable KV v2 Secrets Engine & Store a Secret

```bash
# Enable KV v2 at path 'secret/' (skip if already enabled)
vault secrets enable -path=secret kv-v2

# Store sample secrets for Jenkins
vault kv put secret/jenkins/app \
  DB_USER="admin" \
  DB_PASS="supersecret"
```

### 2. Create a Least-Privilege Policy

Save [jenkins-policy.hcl](jenkins-policy.hcl) and write it to Vault:

```hcl
# jenkins-policy.hcl
path "secret/data/jenkins/*" {
  capabilities = ["read"]
}

path "secret/metadata/jenkins/*" {
  capabilities = ["list", "read"]
}
```

```bash
vault policy write jenkins-policy jenkins-policy.hcl
```

> **Note:** KV **v2** requires `/data/` and `/metadata/` after the mount name (`secret`) in Vault policies.

### 3. Enable AppRole Auth & Create a Role

```bash
# Enable AppRole auth method
vault auth enable approle

# Create a role bound to jenkins-policy
vault write auth/approle/role/jenkins-role \
  token_policies="jenkins-policy" \
  token_ttl=1h \
  token_max_ttl=4h \
  secret_id_ttl=0
```

*(In production, set a finite `secret_id_ttl` and rotate `secret_id` regularly.)*

### 4. Retrieve `role_id` and Generate `secret_id`

```bash
vault read auth/approle/role/jenkins-role/role-id
vault write -f auth/approle/role/jenkins-role/secret-id
```
<img width="1501" height="518" alt="image" src="https://github.com/user-attachments/assets/ec7dbba7-3a1f-4950-8997-4c04e78ab86b" />

Copy both the **`role_id`** and **`secret_id`** values for the next step.



---

## Step 3: Configure Jenkins

### 1. Install the HashiCorp Vault Plugin

1. Open Jenkins UI → **Manage Jenkins** → **Plugins** → **Available plugins**.
2. Search for **`HashiCorp Vault`** (`hashicorp-vault-plugin`).
3. Install the plugin and restart Jenkins if prompted.

<img width="1917" height="610" alt="image" src="https://github.com/user-attachments/assets/0c7b0c28-63cf-4242-be2e-d31a6b3d8e88" />


### 2. Add Vault AppRole Credentials

1. Go to **Manage Jenkins** → **Credentials** → **System** → **Global credentials** → **Add Credentials**.
2. Set the fields:
   - **Kind:** `Vault App Role Credential`
   - **Role ID:** `<paste role_id from Step 2>`
   - **Secret ID:** `<paste secret_id from Step 2>`
   - **Path:** `approle` *(default AppRole mount path)*
   - **ID:** `vault-approle` *(referenced in your Jenkinsfile)*
3. Click **Create**.

<img width="1870" height="856" alt="image" src="https://github.com/user-attachments/assets/da29f876-9d61-4f56-b083-e8d86933131e" />

### 3. Configure Global Vault Settings (Optional)

You can set defaults globally or override them in each `Jenkinsfile`:

1. Go to **Manage Jenkins** → **System** → **Vault Plugin**.
2. Set **Vault URL** to `http://<VAULT_IP>:8200` (or `https://<VAULT_DOMAIN>:8200`).
3. Select **Vault Credential:** `vault-approle`.
4. Set **Engine Version:** `2`.
5. **TLS / HTTPS:** If Vault uses a self-signed certificate, upload the CA certificate under **TLS → Server Certificate** (or check **Skip SSL Verification** for lab environments only).

---

## Step 4: Use Vault Secrets in Your Pipeline

See the ready-to-use pipeline in [Jenkinsfile](Jenkinsfile):

```groovy
pipeline {
    agent any

    stages {
        stage('Fetch Secrets & Run') {
            steps {
                script {
                    def secrets = [
                        [
                            path: 'secret/jenkins/app', // Omit '/data/' in withVault for KV v2
                            engineVersion: 2,
                            secretValues: [
                                [envVar: 'DB_USER', vaultKey: 'DB_USER'],
                                [envVar: 'DB_PASS', vaultKey: 'DB_PASS']
                            ]
                        ]
                    ]

                    def configuration = [
                        vaultUrl: 'http://<VAULT_IP>:8200',
                        vaultCredentialId: 'vault-approle',
                        engineVersion: 2
                    ]

                    withVault([configuration: configuration, vaultSecrets: secrets]) {
                        sh '''
                            echo "Using user: $DB_USER"
                            # $DB_PASS is injected as an env var and masked in Jenkins logs
                        '''
                    }
                }
            }
        }
    }
}
```

---

## Alternative: CLI-Based Integration (Without Plugin)

If you prefer not to install the Jenkins plugin:

1. Install the `vault` CLI inside your Jenkins agent image.
2. Store `role_id` and `secret_id` in Jenkins as **Secret text** credentials (`vault-role-id`, `vault-secret-id`).
3. Authenticate and fetch secrets inside a stage:

```groovy
withCredentials([
    string(credentialsId: 'vault-role-id', variable: 'VAULT_ROLE_ID'),
    string(credentialsId: 'vault-secret-id', variable: 'VAULT_SECRET_ID')
]) {
    sh '''
        export VAULT_ADDR="http://<VAULT_IP>:8200"
        export VAULT_TOKEN=$(vault write -field=token auth/approle/login \
            role_id="$VAULT_ROLE_ID" \
            secret_id="$VAULT_SECRET_ID")

        DB_PASS=$(vault kv get -field=DB_PASS secret/jenkins/app)
        # Run deployment / build commands using $DB_PASS
    '''
}
```

---

## Troubleshooting & Common Pitfalls

| Issue | Cause | Fix |
|---|---|---|
| `"sealed": true` / HTTP `503` on `/v1/sys/health` | Vault is uninitialized or was sealed after a restart | Run `vault operator init` (if `"initialized":false`) or `vault operator unseal` with 3 unseal keys (see [Step 1](#handling-sealed-true-initialize--unseal)) |
| Vault UI returns `404` or blank page | `ui = true` missing in `/etc/vault.d/vault.hcl` | Add `ui = true` in `/etc/vault.d/vault.hcl` and restart Vault (`sudo systemctl restart vault`) |
| `403 permission denied` | Policy path missing `/data/` for KV v2 | Use `path "secret/data/jenkins/*"` in `jenkins-policy.hcl` |
| Empty secret / `404` in `withVault` | Wrong `engineVersion` or `/data/` included in `Jenkinsfile` | Set `engineVersion: 2` and use `path: 'secret/jenkins/app'` (without `/data/`) |
| Connection timed out / refused | Port `8200` blocked or Vault bound only to `127.0.0.1` | Open TCP `8200` in firewall/SG; verify Vault `listener` binds `0.0.0.0:8200` |
| SSL handshake error | Self-signed Vault TLS cert not trusted by Jenkins JVM | Add Vault's CA cert in Jenkins **Vault Plugin → Server Certificate** |
| Secrets printed in logs | Echoing transformed values or disabling masking | Never `echo` raw secrets; `withVault` masks exact injected values automatically |
