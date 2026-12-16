path "secret/data/jenkins/dev/*" {
  capabilities = ["read"]
}

path "secret/metadata/jenkins/dev/*" {
  capabilities = ["list", "read"]
}
