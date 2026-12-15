trigger: none

resources:
  repositories:
  - repository: templates-app-deploy
    type: git
    name: 'DCX-Devops/templates-app-deploy'
    ref: main

parameters:
- name: agentPool
  displayName: 'Agent pool to validate'
  type: string
  default: nonp-dat-self-hosted-platform-shared
  values:
  - nonp-dat-self-hosted-platform-shared
  - deploy-agent

- name: environment
  type: string
  default: dev
  values:
  - dev

- name: coreDbHost
  type: string
  default: zvmdbyocdevcae.int100.cibcfcib.com

- name: sipHost
  type: string
  default: zvmsipyocdevcae.int100.cibcfcib.com

- name: vmPorts
  displayName: 'VM ports to test (space separated)'
  type: string
  default: '22'

- name: aksApiHost
  displayName: 'AKS private API server FQDN (from the cluster Overview page)'
  type: string
  default: 'tbc'

- name: runIdentityCheck
  displayName: 'Run identity/AKS RBAC check (deploy-agent only, needs a real solutionCicdUmi)'
  type: boolean
  default: false

variables:
- group: fluidai-shared
- group: fluidai-${{ parameters.environment }}
- name: results
  value: $(Build.ArtifactStagingDirectory)/results.md

jobs:
- job: ValidateAgent
  displayName: 'DSO-1820 checks on ${{ parameters.agentPool }}'
  timeoutInMinutes: 20
  pool:
    name: ${{ parameters.agentPool }}
  steps:
  - checkout: none

  - bash: |
      {
        echo "# DSO-1820 results: ${{ parameters.agentPool }}"
        echo "Run: $(Build.BuildNumber) | $(date -u '+%Y-%m-%d %H:%M UTC') | Environment: ${{ parameters.environment }}"
        echo
        echo "## 1. Agent"
        echo "- Pool: ${{ parameters.agentPool }}"
        echo "- Agent name: $(Agent.Name)"
        echo "- Host: $(hostname -f 2>/dev/null || hostname)"
        echo "- OS: $(. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME" || uname -sr)"
        echo "- Agent version: $(Agent.Version)"
        echo "- Running as: $(whoami)"
        if [ -f /.dockerenv ] || grep -qaE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null || [ -n "${KUBERNETES_SERVICE_HOST:-}" ]; then
          echo "- Type: container-based"
        else
          echo "- Type: VM-based"
        fi
        echo "- Proxy configured: $([ -n "${HTTPS_PROXY:-${https_proxy:-}}" ] && echo yes || echo no)"
        echo "- Federated token file present: $([ -n "${AZURE_FEDERATED_TOKEN_FILE:-}" ] && [ -f "${AZURE_FEDERATED_TOKEN_FILE}" ] && echo yes || echo no)"
      } | tee -a "$(results)"
    displayName: 'Agent host and type'
    continueOnError: true

  - bash: |
      v() { if command -v "$1" >/dev/null 2>&1; then echo "- $1: $(eval "$2" 2>&1 | head -1)"; else echo "- $1: NOT INSTALLED"; fi; }
      {
        echo
        echo "## 2. Tools (pre-installed on the agent)"
        v az        "az version --query '\"azure-cli\"' -o tsv"
        v kubectl   "kubectl version --client -o yaml | grep gitVersion"
        v helm      "helm version --short"
        v kubelogin "kubelogin --version | grep -i version"
        v podman    "podman --version"
        v docker    "docker --version"
        v ssh       "ssh -V 2>&1"
        v git       "git --version"
      } | tee -a "$(results)"
    displayName: 'Tool versions'
    continueOnError: true

  - bash: |
      test_port() {
        if timeout 5 bash -c "</dev/tcp/$1/$2" 2>/dev/null; then echo "OPEN"; else echo "BLOCKED/UNREACHABLE"; fi
      }
      check_host() {
        local label="$1" host="$2" ports="$3"
        if [ "$host" = "tbc" ]; then echo "- ${label}: NOT TESTED (host not supplied)"; return; fi
        ip=$(getent hosts "$host" | awk '{print $1}' | head -1)
        if [ -n "$ip" ]; then
          echo "- ${label} (${host} -> ${ip}): DNS OK"
        else
          echo "- ${label} (${host}): DNS FAILED"
          return
        fi
        for p in $ports; do echo "  - port ${p}: $(test_port "$host" "$p")"; done
      }
      {
        echo
        echo "## 3. Network connectivity (direct TCP, no proxy, no login)"
        check_host "AKS API server" "${{ parameters.aksApiHost }}" "443"
        check_host "Core DB VM"     "${{ parameters.coreDbHost }}" "${{ parameters.vmPorts }}"
        check_host "SIP/SBC VM"     "${{ parameters.sipHost }}"    "${{ parameters.vmPorts }}"
        check_host "FluidAI ACR"    "$(acrName).azurecr.io"         "443"
        echo
        echo "_A port test proves network reachability only, not SSH or deployment-account access._"
      } | tee -a "$(results)"
    displayName: 'Connectivity tests'
    continueOnError: true

  - ${{ if and(eq(parameters.runIdentityCheck, true), eq(parameters.agentPool, 'deploy-agent')) }}:
    - template: Kubernetes/azAks/template-steps-azAks-CmdLine-umi-kubeLogin.yaml@templates-app-deploy
      parameters:
        aksSubscriptionId: $(subscriptionId)
        aksResourceGroup: $(aksClusterResourceGroup)
        aksResourceName: $(aksClusterName)
        umiClientID: $(solutionCicdUmi)
        tenantID: $(tenantId)
        useFederatedToken: true
        useKubeLogin: false

    - bash: |
        ns="$(fluidaiNamespace)"
        {
          echo
          echo "## 4. Identity and AKS RBAC (${ns})"
          echo "- Azure login: $(az account show --query user.type -o tsv 2>/dev/null || echo FAILED)"
          for check in "create deployments" "create secrets" "create secretproviderclasses.secrets-store.csi.x-k8s.io" \
                       "create roles" "create rolebindings" "get pods/log"; do
            echo "  - ${check} in ${ns}: $(kubectl auth can-i $check -n "$ns" 2>/dev/null || echo no)"
          done
          echo "  - create customresourcedefinitions (cluster-wide, expected no): $(kubectl auth can-i create customresourcedefinitions 2>/dev/null || echo no)"
        } | tee -a "$(results)"
      displayName: 'Identity and RBAC check'
      condition: always()
      continueOnError: true

  - ${{ else }}:
    - bash: |
        {
          echo
          echo "## 4. Identity and AKS RBAC"
          echo "- NOT TESTED: no CI/CD UMI yet (solutionCicdUmi = tbc). Blocked on Terraform Cloud."
          echo "- The team kubeLogin template needs the federated token file, which only exists on deploy-agent."
        } | tee -a "$(results)"
      displayName: 'Identity check (skipped)'

  - bash: cat "$(results)"
    displayName: 'Results summary'
    condition: always()

  - publish: $(Build.ArtifactStagingDirectory)
    artifact: dso-1820-results-${{ parameters.agentPool }}
    displayName: 'Publish results'
    condition: always()
