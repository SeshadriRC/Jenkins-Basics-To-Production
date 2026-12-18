# Provisioning an AWS EC2 Instance as a Jenkins Agent (SSH Launch Method)

This guide walks step by step through provisioning a separate AWS EC2 instance and connecting it to your Jenkins Controller as a permanent **SSH Build Agent**.

---

## Prerequisites

- A running **Jenkins Controller** (for example, Ubuntu EC2 running Jenkins on port `8080` with **Java 21**).
- The **SSH Build Agents** plugin installed on Jenkins (**Manage Jenkins** → **Plugins** → **Installed plugins**).
- Access to the AWS Console (or AWS CLI) in the **same VPC** as your Jenkins Controller.

---

## Step 1: Provision the Agent EC2 Instance (AWS Console)

Launch a new EC2 instance in the **same VPC** as your Jenkins Controller so they can communicate over Private IPs:

1. **Name:** `jenkins-agent-1`
2. **AMI:** Ubuntu Server 24.04 LTS (matching your controller OS)
3. **Instance Type:** `t3.small` or `t3.medium`
   > **Note:** `t3.micro` works for simple shell/Git tests, but Maven, Node, or Docker builds often run out of memory on 1 GB RAM.
4. **Key Pair:** Select an existing `.pem` key pair (or create a new one) so you can SSH in for initial setup.
5. **Network & Security Group (`jenkins-agent-sg`):**
   - **Inbound rule 1:** `SSH (22)` from **My IP** (for your initial setup)
   - **Inbound rule 2:** `SSH (22)` from **your Jenkins Controller's Security Group** (or `<CONTROLLER_PRIVATE_IP>/32`) so Jenkins can connect to the agent
   - **Outbound rules:** Allow all traffic (default, required for `apt`, Git, Docker image pulls, etc.)
6. **Storage:** `20 GB` gp3 (recommended if installing Docker or build toolchains).

Note down the agent's **Public IP** (for your SSH setup session) and **Private IP** (for Jenkins controller-to-agent communication).

---

## Step 2: Prepare the Agent EC2 Instance

SSH into the newly created agent EC2 from your workstation:

```bash
# Connect to the new agent EC2 instance via SSH using your AWS key pair
ssh -i /path/to/your-key.pem ubuntu@<AGENT_PUBLIC_IP>
```

1. **Update packages and install Java 21 (matching the controller) and Git:**

   ```bash
   # Refresh apt package index and upgrade existing system packages
   sudo apt update && sudo apt upgrade -y
   # Install fontconfig (needed by Java), OpenJDK 21 runtime, and Git
   sudo apt install -y fontconfig openjdk-21-jre git
   # Confirm Java 21 is installed and active
   java -version
   ```

2. **Create a dedicated `jenkins` user and agent workspace directory:**

   ```bash
   # Create a system user named 'jenkins' with a home directory and bash shell
   sudo useradd -m -s /bin/bash jenkins
   # Create the remote root directory where Jenkins stores workspaces and agent jars
   sudo mkdir -p /home/jenkins/agent
   # Give the 'jenkins' user ownership of its home and agent directories
   sudo chown -R jenkins:jenkins /home/jenkins
   ```

3. *(Optional)* **Install Docker if your pipelines will build or run containers on this agent:**

   ```bash
   # Install the Docker engine package from Ubuntu repositories
   sudo apt install -y docker.io
   # Add 'jenkins' to the 'docker' group so pipelines can run docker without sudo
   sudo usermod -aG docker jenkins
   # Start Docker immediately and enable it to start automatically on boot
   sudo systemctl enable --now docker
   ```

---

## Step 3: Set Up SSH Key Authentication (Controller → Agent)

Jenkins connects to the agent over SSH using a private key stored in Jenkins Credentials.

1. **On the Jenkins Controller EC2**, generate a dedicated SSH keypair:

   ```bash
   # Generate an Ed25519 SSH keypair with no passphrase for automated Jenkins agent login
   ssh-keygen -t ed25519 -f ~/.ssh/jenkins_agent_key -N "" -C "jenkins-controller"
   # Print the public key so you can copy it to the agent EC2
   cat ~/.ssh/jenkins_agent_key.pub
   ```

   Copy the full output of `jenkins_agent_key.pub`.

2. **On the Agent EC2**, add the public key to `/home/jenkins/.ssh/authorized_keys`:

   ```bash
   # Create the .ssh directory under /home/jenkins as the 'jenkins' user
   sudo -u jenkins mkdir -p /home/jenkins/.ssh
   # Restrict .ssh directory permissions to owner-only (required by OpenSSH)
   sudo -u jenkins chmod 700 /home/jenkins/.ssh
   # Write the controller's public key into the agent's authorized_keys file
   echo "<PASTE_PUBLIC_KEY_HERE>" | sudo -u jenkins tee /home/jenkins/.ssh/authorized_keys
   # Restrict authorized_keys permissions to owner read/write only (required by OpenSSH)
   sudo -u jenkins chmod 600 /home/jenkins/.ssh/authorized_keys
   ```

3. **Test SSH connectivity from the Controller EC2** before touching the Jenkins UI:

   ```bash
   # Verify the controller can SSH into the agent as 'jenkins' over its Private IP
   ssh -i ~/.ssh/jenkins_agent_key jenkins@<AGENT_PRIVATE_IP>
   ```

   Accept the host fingerprint prompt if asked. Once you get a shell prompt as `jenkins@...`, type `exit` to return to the controller.

---

## Step 4: Add Credentials & Register the Node in Jenkins UI

1. **Verify the SSH Build Agents plugin:**
   - Navigate to **Manage Jenkins** → **Plugins** → **Installed plugins** and verify **SSH Build Agents** is installed (otherwise install it from **Available plugins**).
  
   <img width="1917" height="663" alt="image" src="https://github.com/user-attachments/assets/52a4857e-08c9-4838-8aeb-15148a2b194a" />


2. **Add the SSH Private Key to Jenkins Credentials:**
   - Navigate to **Manage Jenkins** → **Credentials** → **System** → **Global credentials (unrestricted)** → **Add Credentials**
   - **Kind:** `SSH Username with private key`
   - **ID:** `ec2-agent-ssh-key`
   - **Username:** `jenkins`
   - **Private Key:** Select **Enter directly** → **Add**, then paste the contents of `~/.ssh/jenkins_agent_key` from the controller:
     ```bash
     # Display the private key on the controller to paste into Jenkins Credentials
     cat ~/.ssh/jenkins_agent_key
     ```
   - Click **Create**.

<img width="713" height="831" alt="image" src="https://github.com/user-attachments/assets/b8ffb3cb-a412-4caf-8828-aba8c38588d5" />

<img width="1487" height="858" alt="image" src="https://github.com/user-attachments/assets/60f622aa-6733-4e65-a985-4c542dae3e97" />

<img width="1917" height="586" alt="image" src="https://github.com/user-attachments/assets/ac77ac85-b655-4e88-bbf1-a3f193f96aa6" />

3. **Create the Agent Node:**
   - Navigate to **Manage Jenkins** → **Nodes** → **New Node**
   - **Node name:** `ec2-agent-1`
   - Select **Permanent Agent** → Click **Create**
   - Configure the node fields:
     - **Number of executors:** `2`
     - **Remote root directory:** `/home/jenkins/agent`
     - **Labels:** `ec2-agent linux`
     - **Usage:** *Only build jobs with label expressions matching this node* (recommended for practice so jobs target this node explicitly)
     - **Launch method:** **Launch agents via SSH**
       - **Host:** `<AGENT_PRIVATE_IP>`
       - **Credentials:** `jenkins` (`ec2-agent-ssh-key`)
       - **Host Key Verification Strategy:** `Manually trusted key Verification Strategy` (or `Non verifying Verification Strategy` for quick lab practice)
   - Click **Save**.

4. **Verify Node Connection:**
   - Open `ec2-agent-1` under **Nodes** → **Log**.
   - Within a few seconds, the log should end with:
     ```text
     Agent successfully connected and online
     ```

<img width="1767" height="582" alt="image" src="https://github.com/user-attachments/assets/9c4ff844-8814-4a7c-bc19-5ff581cff20c" />
<img width="1917" height="876" alt="image" src="https://github.com/user-attachments/assets/e3a321cc-61bc-4af4-829f-f0526509ffaf" />
<img width="1917" height="846" alt="image" src="https://github.com/user-attachments/assets/fa645650-1469-42d4-b10c-c433621d5bf3" />
<img width="1917" height="796" alt="image" src="https://github.com/user-attachments/assets/e0fb87f8-1c01-407f-bf2f-c9a46dcc9bbf" />
<img width="1902" height="745" alt="image" src="https://github.com/user-attachments/assets/a6b39d3a-fb1b-4932-b4a5-1c4424948a78" />
<img width="1912" height="677" alt="image" src="https://github.com/user-attachments/assets/6c57724e-d345-42ab-8a38-ca85429d98bf" />

---

## Step 5: Verify with a Test Pipeline

Create a new **Pipeline** job in Jenkins and run the following Jenkinsfile to confirm builds execute on the new EC2 agent rather than the `built-in` controller node:

```groovy
pipeline {
    agent {
        // Schedule this pipeline only on nodes carrying the 'ec2-agent' label
        label 'ec2-agent'
    }
    stages {
        stage('Verify EC2 Agent') {
            steps {
                sh '''
                    # Confirm the hostname of the EC2 instance running this build
                    echo "Running on host: $(hostname)"
                    # Confirm the OS user executing the pipeline commands ('jenkins')
                    echo "User: $(whoami)"
                    # Confirm the Private IP matches the new agent EC2
                    echo "Private IP: $(hostname -I)"
                    # Verify Java and Git are available in PATH on the agent
                    java -version
                    git --version
                '''
            }
        }
    }
}
```

Check **Console Output** for `Running on ec2-agent-1` and verify the printed hostname and Private IP match your new EC2 instance.

<img width="1917" height="977" alt="image" src="https://github.com/user-attachments/assets/7c7cedf9-6c6c-43f8-a76a-52f5ede82893" />

---

## Troubleshooting

- **Connection timed out:** Confirm port `22` is allowed in the agent's Security Group from the controller's Security Group or Private IP, and verify you used the agent's Private IP (same VPC).
- **`Server rejected the 1 private key(s) for ...` / `Authentication failed`:** Linux usernames are case-sensitive—check that the **Username** in Jenkins Credentials (`ec2-agent-ssh-key`) is lowercase `jenkins` (not `Jenkins`) and matches the OS user on the agent EC2.
- **Permission denied (publickey):** Confirm `/home/jenkins/.ssh` has permissions `700`, `/home/jenkins/.ssh/authorized_keys` has permissions `600`, and both are owned by `jenkins:jenkins`.
- **Java / Remoting launch failure:** Ensure Java 21 is installed on the agent and `java -version` succeeds when run as the `jenkins` user.
- **Docker permission denied:** Ensure `sudo usermod -aG docker jenkins` was run and disconnect/reconnect the agent in Jenkins UI so the new group membership takes effect.
