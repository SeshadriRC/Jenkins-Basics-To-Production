path "secret/data/jenkins/prod/*" {
  capabilities = ["read"]
}

path "secret/metadata/jenkins/prod/*" {
  capabilities = ["list", "read"]
}
