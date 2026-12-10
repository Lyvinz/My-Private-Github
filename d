trigger: none

resources:
  repositories:
  - repository: templates-app-deploy
    type: git
    name: 'DCX-Devops/templates-app-deploy'
    ref: main
  - repository: fluidgpt
    type: git
    name: 'Data Engineering/fluidgpt-helm'
    ref: refs/heads/main

parameters:
- name: targetEnv
  type: string
  values:
    - dev
    - sit
    - uat
    - prod

- name: helmChartTargetVersion
  type: string
  values:
    - 0.1.0

- name: region
  type: string
  default: cac
  values:
    - cac
    - cae

- name: manualTrigger
  displayName: 'Manual trigger (deploy stage waits for Run stage)'
  type: boolean
  default: true

- name: publishChart
  displayName: 'Publish chart to ACR (new chart version, non-prod only)'
  type: boolean
  default: false

- name: dryRun
  displayName: 'Dry run (validate against the cluster, change nothing)'
  type: boolean
  default: false

variables:
- ${{ if eq(parameters.targetEnv, 'prod') }}:
  - group: fluidai-${{ parameters.targetEnv }}-${{ parameters.region }}
  - group: fluidai-shared-prod
- ${{ else }}:
  - group: fluidai-${{ parameters.targetEnv }}
  - group: fluidai-shared
- name: fluidaiHelmChartName
  value: new-chart
- name: helmVersion
  value: '3.17.3'
- name: kubectlVersion
  value: '1.32.3'
- name: chartPath
  value: $(Pipeline.Workspace)/fluidgpt-helm
- name: chartRepo
  value: oci://$(acrName).azurecr.io/$(helmPath)

stages:
- stage: 'Validate_Chart'
  jobs:
  - job: 'Lint_And_Policy'
    displayName: 'Validate FluidAI Chart ${{ parameters.helmChartTargetVersion }}'
    pool:
      name: nonp-dat-self-hosted-platform-shared
    steps:
    - checkout: fluidgpt
      path: fluidgpt-helm
      displayName: 'Checkout fluidgpt-helm Repo'

    - task: HelmInstaller@1
      displayName: 'Install Helm $(helmVersion)'
      inputs:
        helmVersionToInstall: $(helmVersion)

    - bash: |
        set -euo pipefail
        chartName=$(awk '/^name:/{print $2; exit}' "$(chartPath)/Chart.yaml")
        chartVersion=$(awk '/^version:/{gsub(/"/,"",$2); print $2; exit}' "$(chartPath)/Chart.yaml")
        helm version --short
        echo "Chart: $chartName $chartVersion (fluidgpt-helm commit $(git -C "$(chartPath)" rev-parse --short HEAD))"
        if [ "$chartName" != "$(fluidaiHelmChartName)" ]; then
          echo "##vso[task.logissue type=error]Chart.yaml name is $chartName but the pipeline expects $(fluidaiHelmChartName)"
          exit 1
        fi
        if [ "$chartVersion" != "${{ parameters.helmChartTargetVersion }}" ]; then
          echo "##vso[task.logissue type=error]Chart.yaml version is $chartVersion but helmChartTargetVersion is ${{ parameters.helmChartTargetVersion }}"
          exit 1
        fi
        for f in values-${{ parameters.targetEnv }}.yaml secret_provider-${{ parameters.targetEnv }}.yml; do
          [ -f "$(chartPath)/$f" ] || { echo "##vso[task.logissue type=error]$f not found in fluidgpt-helm"; exit 1; }
        done
      displayName: 'Check Chart Version and Environment Files'

    - bash: |
        set -euo pipefail
        mkdir -p rendered
        for env in dev sit uat prod; do
          f="$(chartPath)/values-${env}.yaml"
          [ -f "$f" ] || { echo "##vso[task.logissue type=warning]values-${env}.yaml not found - skipping"; continue; }
          echo "=== ${env} ==="
          helm lint "$(chartPath)" -f "$f"
          helm template $(fluidaiReleaseName) "$(chartPath)" -f "$f" > "rendered/${env}.yaml"
        done

        fail=0
        bad=$(grep -hE '^[[:space:]]*-?[[:space:]]*image:' rendered/*.yaml \
                | sed -E 's/^[[:space:]]*-?[[:space:]]*image:[[:space:]]*//' | tr -d "\"'" \
                | awk -F/ '{ last=$NF; if (last !~ /[:@]/ || last ~ /:latest$/ || last ~ /-latest$/ || last ~ /:$/) print $0 }' \
                | sort -u || true)
        if [ -n "$bad" ]; then
          echo "Images without an explicit version:"
          echo "$bad"
          echo "##vso[task.logissue type=error]Images are untagged or use latest - pin explicit versions in the values files"
          fail=1
        fi
        if grep -nE '^kind:\s*(StorageClass|ClusterRole|ClusterRoleBinding|Namespace|CustomResourceDefinition|PersistentVolume)\s*$' rendered/*.yaml; then
          echo "##vso[task.logissue type=error]Cluster-scoped resources in chart - move to platform team or disable"
          fail=1
        fi
        exit $fail
      displayName: 'Helm Lint, Template and Policy Checks'

    - publish: rendered
      artifact: rendered-manifests
      displayName: 'Publish Rendered Manifests'
      condition: always()

- ${{ if and(eq(parameters.publishChart, true), ne(parameters.targetEnv, 'prod')) }}:
  - stage: 'Publish_Chart'
    dependsOn: Validate_Chart
    jobs:
    - job: 'Package_And_Push'
      displayName: 'Publish FluidAI Chart ${{ parameters.helmChartTargetVersion }} to ACR'
      pool:
        name: nonp-dat-self-hosted-platform-shared
      steps:
      - checkout: fluidgpt
        path: fluidgpt-helm
        displayName: 'Checkout fluidgpt-helm Repo'

      - task: HelmInstaller@1
        displayName: 'Install Helm $(helmVersion)'
        inputs:
          helmVersionToInstall: $(helmVersion)

      - template: Kubernetes/Helm/template-steps-helm-CmdLine-acrLogin.yaml@templates-app-deploy
        parameters:
          authenticationMethod: 'Scope Map Token'
          acrResourceName: $(acrName)
          authUserId: $(apiAcrToken)
          authSecret: $(apiAcrTokenPassword)

      - bash: |
          set -euo pipefail
          unset http_proxy https_proxy no_proxy
          if helm show chart $(chartRepo)/$(fluidaiHelmChartName) --version ${{ parameters.helmChartTargetVersion }} >/dev/null 2>&1; then
            echo "##vso[task.logissue type=error]$(fluidaiHelmChartName) ${{ parameters.helmChartTargetVersion }} is already published. Bump the chart version in fluidgpt-helm and add it to helmChartTargetVersion."
            exit 1
          fi
          helm package "$(chartPath)" --destination "$(Build.ArtifactStagingDirectory)"
          helm push "$(Build.ArtifactStagingDirectory)/$(fluidaiHelmChartName)-${{ parameters.helmChartTargetVersion }}.tgz" $(chartRepo)
          helm show chart $(chartRepo)/$(fluidaiHelmChartName) --version ${{ parameters.helmChartTargetVersion }}
          echo "Published $(fluidaiHelmChartName) ${{ parameters.helmChartTargetVersion }} from fluidgpt-helm commit $(git -C "$(chartPath)" rev-parse --short HEAD)"
        displayName: 'Helm Package, Push and Verify'

- stage: 'Helm_Deploy'
  displayName: 'Helm Deploy ${{ upper(parameters.targetEnv) }}'
  ${{ if eq(parameters.manualTrigger, true) }}:
    trigger: manual
  ${{ if and(eq(parameters.publishChart, true), ne(parameters.targetEnv, 'prod')) }}:
    dependsOn: Publish_Chart
  ${{ else }}:
    dependsOn: Validate_Chart
  jobs:
  - deployment: 'Helm_Deploy_Application'
    displayName: 'Helm Deploy FluidAI Chart ${{ parameters.helmChartTargetVersion }} to ${{ parameters.targetEnv }}'
    environment: fluidai-${{ parameters.targetEnv }}
    ${{ if eq(parameters.targetEnv, 'prod') }}:
      pool:
        name: deploy-agent-${{ parameters.targetEnv }}-${{ parameters.region }}
    ${{ else }}:
      pool:
        name: nonp-dat-self-hosted-platform-shared
    strategy:
      runOnce:
        deploy:
          steps:
          - checkout: fluidgpt
            path: fluidgpt-helm
            displayName: 'Checkout fluidgpt-helm Repo (values + secret provider)'

          - task: HelmInstaller@1
            displayName: 'Install Helm $(helmVersion)'
            inputs:
              helmVersionToInstall: $(helmVersion)

          - task: KubectlInstaller@0
            displayName: 'Install kubectl $(kubectlVersion)'
            inputs:
              kubectlVersion: $(kubectlVersion)

          - template: Kubernetes/azAks/template-steps-azAks-CmdLine-umi-kubeLogin.yaml@templates-app-deploy
            parameters:
              aksSubscriptionId: $(subscriptionId)
              aksResourceGroup: $(aksClusterResourceGroup)
              aksResourceName: $(aksClusterName)
              umiClientID: $(solutionCicdUmi)
              tenantID: $(tenantId)
              useFederatedToken: true
              useKubeLogin: false

          - template: Kubernetes/Helm/template-steps-helm-CmdLine-acrLogin.yaml@templates-app-deploy
            parameters:
              authenticationMethod: 'Scope Map Token'
              acrResourceName: $(acrName)
              authUserId: $(apiAcrToken)
              authSecret: $(apiAcrTokenPassword)

          - bash: |
              set -euo pipefail
              kubectl create secret generic azure-key-vault-secret \
                --from-literal=keyVaultName=$(keyVaultName) \
                -n $(fluidaiNamespace) --dry-run=client -o yaml \
                | kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} -f -
            displayName: "Create Key Vault Name Secret${{ iif(eq(parameters.dryRun, true), ' (dry run)', '') }}"

          - bash: |
              set -euo pipefail
              kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} \
                -n $(fluidaiNamespace) -f $(chartPath)/secret_provider-${{ parameters.targetEnv }}.yml
            displayName: "Apply SecretProviderClass${{ iif(eq(parameters.dryRun, true), ' (dry run)', '') }}"

          - bash: helm history $(fluidaiReleaseName) -n $(fluidaiNamespace) --max 5 || true
            displayName: 'Helm History (before)'

          - ${{ if eq(parameters.dryRun, true) }}:
            - bash: |
                set -euo pipefail
                unset http_proxy https_proxy no_proxy
                helm upgrade --install $(fluidaiReleaseName) $(chartRepo)/$(fluidaiHelmChartName) \
                  --version ${{ parameters.helmChartTargetVersion }} \
                  --namespace $(fluidaiNamespace) \
                  -f $(chartPath)/values-${{ parameters.targetEnv }}.yaml \
                  --set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                  --dry-run=server
              displayName: 'Helm Upgrade (dry run - no changes made)'

          - ${{ else }}:
            - template: Kubernetes/Helm/template-steps-helm-CmdLine-upgrade_install.yaml@templates-app-deploy
              parameters:
                helmChartReleaseName: $(fluidaiReleaseName)
                helmChartPath: '$(chartRepo)/$(fluidaiHelmChartName)'
                helmChartTargetVersion: ${{ parameters.helmChartTargetVersion }}
                helmChartTargetNamespace: $(fluidaiNamespace) 
                helmValuesPath: '$(chartPath)/values-${{ parameters.targetEnv }}.yaml'
                helmArguments: "--set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                                --atomic --timeout 15m --history-max 10 \
                                --description 'build $(Build.BuildNumber) chart ${{ parameters.helmChartTargetVersion }}'"
                setNoProxy: true

            - bash: |
                set -euo pipefail
                helm history $(fluidaiReleaseName) -n $(fluidaiNamespace) --max 5
                kubectl rollout status deployment/fluid-gpt-engine -n $(fluidaiNamespace) --timeout=5m
                kubectl get pods -n $(fluidaiNamespace)
              displayName: 'Verify Deployment'

          - bash: |
              echo "Recent namespace events:"
              kubectl get events -n $(fluidaiNamespace) --sort-by=.metadata.creationTimestamp | tail -50
              kubectl logs deployment/fluid-gpt-engine -n $(fluidaiNamespace) --tail=50 || true
            displayName: 'Debug FluidAI'
            condition: always()
