nslookup e6e938f57eb60c01b29f2737e4b22bf6-priv.portal.hcp.canadacentral.azmk8s.io
curl -sk -o /dev/null -w "%{http_code}\n" --noproxy '*' https://e6e938f57eb60c01b29f2737e4b22bf6-priv.portal.hcp.canadacentral.azmk8s.io/healthz

az login --use-device-code
az account set --subscription 3f90d372-6ae2-4c62-87bd-b7b5b8f6cf63

az aks get-credentials -g z-rg-dat-shared-dev-cac-pbc -n z-aks-dat-shared-dev-cac-pbc --file ~/fluidai-kubeconfig
export KUBECONFIG=~/fluidai-kubeconfig
kubelogin convert-kubeconfig -l azurecli

export NO_PROXY=$NO_PROXY,.azmk8s.io
kubectl get pods -n fluidai-dev -o wide
kubectl auth can-i --list -n fluidai-dev
