# Least-privilege Vault policy for Jenkins (KV v2)
# Apply on the Vault server with:
#   vault policy write jenkins-policy jenkins-policy.hcl

path "secret/data/jenkins/*" {
  capabilities = ["read"]
}

path "secret/metadata/jenkins/*" {
  capabilities = ["list", "read"]
}
