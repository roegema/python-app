# Documents for python-app

This application has two endpoints:

- api/v1/info
- api/v1/healthz

The info endpoint reports the deployed image's `commit_id` and the triggering GitHub commit's `commit_message`. The CI workflow updates both values in the Helm chart.

# How to access the app?

You can access the app at `https://python-app.test.com/api/v1/info`.

# Roadmap

See the [project roadmap](roadmap.md).
