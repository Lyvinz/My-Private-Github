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

- name: environments
  displayName: 'Environments (one deploy stage each)'
  type: object
  default:
    - dev

- name: manualTrigger
  displayName: 'Deploy stages wait for a manual Run click (like cicd-pbb helm-deploy.yaml)'
  type: boolean
  default: true

- name: publishChart
  displayName: 'Build and push chart to ACR (new chart version)'
  type: boolean
  default: false

- name: dryRun
  displayName: 'Dry run (validate against the cluster, change nothing)'
  type: boolean
  default: false

variables:
- name: fluidaiHelmChartName
  value: new-chart
- name: helmVersion   # Build stage only (VM agent has no Helm); deploy-agent uses its preinstalled Helm
  value: '3.17.3'
- name: chartPath
  value: $(Pipeline.Workspace)/fluidgpt-helm

stages:
- stage: Build
  displayName: 'Build and Push Helm Chart'
  variables:
  - group: fluidai-shared
  - name: chartRepo
    value: oci://$(acrName).azurecr.io/$(helmPath)
  jobs:
  - job: BuildAndPushChart
    displayName: 'Build and Push Helm Chart'
    pool:
      name: $(buildPool)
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

    - ${{ if eq(parameters.publishChart, true) }}:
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
        displayName: 'HELM Package and Push Chart'

    - ${{ else }}:
      - bash: |
          set -euo pipefail
          unset http_proxy https_proxy no_proxy
          helm pull $(chartRepo)/$(fluidaiHelmChartName) --version ${{ parameters.helmChartTargetVersion }} \
            --destination "$(Build.ArtifactStagingDirectory)"
        displayName: 'Verify and Pull Chart ${{ parameters.helmChartTargetVersion }} from ACR'

    - task: PublishPipelineArtifact@1
      displayName: 'Publish Helm Chart Artifact'
      inputs:
        targetPath: '$(Build.ArtifactStagingDirectory)/$(fluidaiHelmChartName)-${{ parameters.helmChartTargetVersion }}.tgz'
        artifact: 'helm-chart'

- ${{ each env in parameters.environments }}:
  - stage: Release_${{ env }}_${{ parameters.region }}
    displayName: 'Deploy ${{ env }}_${{ parameters.region }} Environment for fluidai'
    # Manual stages cannot have dependencies, so they are standalone and you click Run once Build is green.
    # The helm-chart artifact from Build is still downloaded from this same run.
    ${{ if eq(parameters.manualTrigger, true) }}:
      trigger: manual
      dependsOn: []
    ${{ else }}:
      dependsOn: Build
      condition: succeeded('Build')
    variables:
    - ${{ if eq(env, 'prod') }}:
      - group: fluidai-prod-${{ parameters.region }}
      - group: fluidai-shared-prod
    - ${{ else }}:
      - group: fluidai-${{ env }}
      - group: fluidai-shared
    - name: chartPackage
      value: $(Pipeline.Workspace)/helm-chart/$(fluidaiHelmChartName)-${{ parameters.helmChartTargetVersion }}.tgz
    jobs:
    - deployment: DeployFluidaiHelm
      displayName: 'Deploy fluidai using Helm to ${{ env }} Environment'
      environment: fluidai-${{ env }}
      ${{ if eq(env, 'prod') }}:
        pool:
          name: deploy-agent-prod-${{ parameters.region }}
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

            - download: current
              artifact: helm-chart
              displayName: 'Download Helm Chart Artifact'

            # Helm and kubectl come preinstalled on the deploy-agent image (same as cicd-pbb helm-deploy.yaml).
            - bash: |
                set -e
                helm version --short
                kubectl version --client
              displayName: 'Show preinstalled Helm and kubectl versions'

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
                set -euo pipefail
                kubectl create secret generic azure-key-vault-secret \
                  --from-literal=keyVaultName=$(keyVaultName) \
                  -n $(fluidaiNamespace) --dry-run=client -o yaml \
                  | kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} -f -
                kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} \
                  -n $(fluidaiNamespace) -f $(chartPath)/secret_provider-${{ env }}.yml
              displayName: "Apply Key Vault Secret and SecretProviderClass${{ iif(eq(parameters.dryRun, true), ' (dry run)', '') }}"

            - ${{ if eq(parameters.dryRun, true) }}:
              - bash: |
                  set -euo pipefail
                  unset http_proxy https_proxy no_proxy
                  helm upgrade --install $(fluidaiReleaseName) $(chartPackage) \
                    --namespace $(fluidaiNamespace) \
                    -f $(chartPath)/values-${{ env }}.yaml \
                    --set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                    --dry-run=server
                displayName: 'HELM Upgrade/Install (dry run - no changes made)'

            - ${{ else }}:
              - template: Kubernetes/Helm/template-steps-helm-CmdLine-upgrade_install.yaml@templates-app-deploy
                parameters:
                  helmChartReleaseName: $(fluidaiReleaseName)
                  helmChartPath: '$(chartPackage)'
                  helmChartTargetVersion: ${{ parameters.helmChartTargetVersion }}
                  helmChartTargetNamespace: $(fluidaiNamespace)
                  helmValuesPath: '$(chartPath)/values-${{ env }}.yaml'
                  helmArguments: "--set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                                  --atomic --timeout 15m --history-max 10"
                  setNoProxy: true
