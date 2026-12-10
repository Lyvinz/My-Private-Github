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
  displayName: 'Package and push chart to ACR (new chart version, non-prod only)'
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
- name: chartPath
  value: $(Pipeline.Workspace)/fluidgpt-helm
- name: chartRepo
  value: oci://$(acrName).azurecr.io/$(helmPath)

stages:
- ${{ if and(eq(parameters.publishChart, true), ne(parameters.targetEnv, 'prod')) }}:
  - stage: 'Package_And_Push_Chart'
    displayName: 'Package and Push Helm Chart'
    jobs:
    - job: 'Package_And_Push_Helm_Chart'
      displayName: 'Package and Push Helm Chart'
      pool:
        name: deploy-agent
      steps:
      - checkout: fluidgpt
        path: fluidgpt-helm
        displayName: 'Checkout fluidgpt-helm Repo'

      - template: Kubernetes/Helm/template-steps-helm-CmdLine-acrLogin.yaml@templates-app-deploy
        parameters:
          authenticationMethod: 'Scope Map Token'
          acrResourceName: $(acrName)
          authUserId: $(apiAcrToken)
          authSecret: $(apiAcrTokenPassword)

      - bash: |
          set -euo pipefail
          unset http_proxy https_proxy no_proxy
          chartVersion=$(awk '/^version:/{gsub(/"/,"",$2); print $2; exit}' "$(chartPath)/Chart.yaml")
          if [ "$chartVersion" != "${{ parameters.helmChartTargetVersion }}" ]; then
            echo "##vso[task.logissue type=error]Chart.yaml version is $chartVersion but helmChartTargetVersion is ${{ parameters.helmChartTargetVersion }}"
            exit 1
          fi
          if helm show chart $(chartRepo)/$(fluidaiHelmChartName) --version ${{ parameters.helmChartTargetVersion }} >/dev/null 2>&1; then
            echo "##vso[task.logissue type=error]$(fluidaiHelmChartName) ${{ parameters.helmChartTargetVersion }} is already in ACR. Bump the chart version."
            exit 1
          fi
          helm package "$(chartPath)" --destination "$(Build.ArtifactStagingDirectory)"
          helm push "$(Build.ArtifactStagingDirectory)/$(fluidaiHelmChartName)-${{ parameters.helmChartTargetVersion }}.tgz" $(chartRepo)
        displayName: 'HELM Package and Push'

- stage: 'Helm_Deploy'
  displayName: 'Deploy ${{ parameters.targetEnv }}_${{ parameters.region }} Environment for fluidai'
  ${{ if eq(parameters.manualTrigger, true) }}:
    trigger: manual
  ${{ if and(eq(parameters.publishChart, true), ne(parameters.targetEnv, 'prod')) }}:
    dependsOn: Package_And_Push_Chart
  ${{ else }}:
    dependsOn: []
  jobs:
  - deployment: 'Deploy_fluidai_Helm'
    displayName: 'Deploy fluidai using Helm to ${{ parameters.targetEnv }} Environment'
    environment: fluidai-${{ parameters.targetEnv }}
    ${{ if eq(parameters.targetEnv, 'prod') }}:
      pool:
        name: deploy-agent-${{ parameters.targetEnv }}-${{ parameters.region }}
    ${{ else }}:
      pool:
        name: deploy-agent
    strategy:
      runOnce:
        deploy:
          steps:
          - checkout: fluidgpt
            path: fluidgpt-helm
            displayName: 'Checkout fluidgpt-helm Repo'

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
              kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} \
                -n $(fluidaiNamespace) -f $(chartPath)/secret_provider-${{ parameters.targetEnv }}.yml
            displayName: "Apply Key Vault Secret and SecretProviderClass${{ iif(eq(parameters.dryRun, true), ' (dry run)', '') }}"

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
              displayName: 'HELM Upgrade/Install (dry run - no changes made)'

          - ${{ else }}:
            - template: Kubernetes/Helm/template-steps-helm-CmdLine-upgrade_install.yaml@templates-app-deploy
              parameters:
                helmChartReleaseName: $(fluidaiReleaseName)
                helmChartPath: '$(chartRepo)/$(fluidaiHelmChartName)'
                helmChartTargetVersion: ${{ parameters.helmChartTargetVersion }}
                helmChartTargetNamespace: $(fluidaiNamespace)
                helmValuesPath: '$(chartPath)/values-${{ parameters.targetEnv }}.yaml'
                helmArguments: "--set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                                --atomic --timeout 15m --history-max 10"
                setNoProxy: true
