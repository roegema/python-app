# python-app

`./setup-app-env.sh` creates or restarts the `backstage` kind cluster and waits
for its Kubernetes API before installing the application dependencies. It stops
other kind clusters. Argo CD is installed using `charts/argocd/values-argo.yaml`;
the script stops on installation or initial-password retrieval errors.
