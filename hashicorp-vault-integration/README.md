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

## Step 1: Verify Network Connectivity (Jenkins → Vault)

Vault listens on port **`8200`** by default. Ensure the Vault server's firewall / AWS Security Group allows inbound TCP `8200` from the Jenkins server's IP.

Test from the Jenkins host (and from inside the Jenkins controller/agent container if Jenkins runs in Docker):

```bash
# Use https:// if TLS is configured on Vault
curl -s http://<VAULT_IP>:8200/v1/sys/health
```

A JSON response (containing `"initialized":true`, `"sealed":false`, etc.) confirms network connectivity.

> **Docker Note:** If Jenkins runs in Docker (`jenkins-controller` / `jenkins-agent`), test `curl` from inside the container (`docker exec -it <container> curl -s http://<VAULT_IP>:8200/v1/sys/health`) to verify container-to-remote-host routing.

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
| `403 permission denied` | Policy path missing `/data/` for KV v2 | Use `path "secret/data/jenkins/*"` in `jenkins-policy.hcl` |
| Empty secret / `404` in `withVault` | Wrong `engineVersion` or `/data/` included in `Jenkinsfile` | Set `engineVersion: 2` and use `path: 'secret/jenkins/app'` (without `/data/`) |
| Connection timed out / refused | Port `8200` blocked or Vault bound only to `127.0.0.1` | Open TCP `8200` in firewall/SG; verify Vault `listener` binds `0.0.0.0:8200` |
| SSL handshake error | Self-signed Vault TLS cert not trusted by Jenkins JVM | Add Vault's CA cert in Jenkins **Vault Plugin → Server Certificate** |
| Secrets printed in logs | Echoing transformed values or disabling masking | Never `echo` raw secrets; `withVault` masks exact injected values automatically |
