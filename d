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

- name: publishChart
  displayName: 'Package and push chart to ACR (new chart version)'
  type: boolean
  default: false

- name: dryRun
  displayName: 'Dry run (validate against the cluster, change nothing)'
  type: boolean
  default: false

variables:
- name: fluidaiHelmChartName
  value: new-chart
- name: helmVersion
  value: '3.17.3'
- name: kubectlVersion
  value: '1.32.3'
- name: chartPath
  value: $(Pipeline.Workspace)/fluidgpt-helm

stages:
- stage: 'Package_And_Push_Chart'
  displayName: 'Package and Push Helm Chart'
  variables:
  - group: fluidai-shared
  - name: chartRepo
    value: oci://$(acrName).azurecr.io/$(helmPath)
  jobs:
  - job: 'Package_And_Push_Helm_Chart'
    displayName: 'Package and Push Helm Chart'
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
        displayName: 'HELM Package and Push'

    - ${{ else }}:
      - bash: |
          set -euo pipefail
          unset http_proxy https_proxy no_proxy
          helm show chart $(chartRepo)/$(fluidaiHelmChartName) --version ${{ parameters.helmChartTargetVersion }}
        displayName: 'Verify Chart ${{ parameters.helmChartTargetVersion }} in ACR'

- ${{ each env in parameters.environments }}:
  - stage: 'Deploy_${{ env }}_${{ parameters.region }}'
    displayName: 'Deploy ${{ env }}_${{ parameters.region }} Environment for fluidai'
    trigger: manual
    dependsOn: Package_And_Push_Chart
    variables:
    - ${{ if eq(env, 'prod') }}:
      - group: fluidai-prod-${{ parameters.region }}
      - group: fluidai-shared-prod
    - ${{ else }}:
      - group: fluidai-${{ env }}
      - group: fluidai-shared
    - name: chartRepo
      value: oci://$(acrName).azurecr.io/$(helmPath)
    jobs:
    - deployment: 'Deploy_fluidai_Helm'
      displayName: 'Deploy fluidai using Helm to ${{ env }} Environment'
      environment: fluidai-${{ env }}
      ${{ if eq(env, 'prod') }}:
        pool:
          name: deploy-agent-prod-${{ parameters.region }}
      ${{ else }}:
        pool:
          name: nonp-dat-self-hosted-platform-shared
      strategy:
        runOnce:
          deploy:
            steps:
            - checkout: fluidgpt
              path: fluidgpt-helm
              displayName: 'Checkout fluidgpt-helm Repo'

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
                kubectl apply ${{ iif(eq(parameters.dryRun, true), '--dry-run=server', '') }} \
                  -n $(fluidaiNamespace) -f $(chartPath)/secret_provider-${{ env }}.yml
              displayName: "Apply Key Vault Secret and SecretProviderClass${{ iif(eq(parameters.dryRun, true), ' (dry run)', '') }}"

            - ${{ if eq(parameters.dryRun, true) }}:
              - bash: |
                  set -euo pipefail
                  unset http_proxy https_proxy no_proxy
                  helm upgrade --install $(fluidaiReleaseName) $(chartRepo)/$(fluidaiHelmChartName) \
                    --version ${{ parameters.helmChartTargetVersion }} \
                    --namespace $(fluidaiNamespace) \
                    -f $(chartPath)/values-${{ env }}.yaml \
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
                  helmValuesPath: '$(chartPath)/values-${{ env }}.yaml'
                  helmArguments: "--set fluidgptBackendGeneralCredentials.azureKeyVault.secretName=azure-key-vault-secret \
                                  --atomic --timeout 15m --history-max 10"
                  setNoProxy: true
