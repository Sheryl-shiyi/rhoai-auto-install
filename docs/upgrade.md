# Moving to the next RHOAI release

We use the RHOAI release that rhoai-maas-guide is validated on. When the guide moves:

1. **Read what changed in the guide** between the commit in `docs/versions.md` and its new one:
   `git log --oneline <old>..<new> -- manifests scripts/setup-maas.sh`, plus its changelog and
   post-upgrade troubleshooting pages.
2. **Bring the changes in**: new DSC components or fields (`charts/platform`), Gateway or
   Kuadrant changes (`charts/platform-config`, `charts/maas`), new install steps or waits
   (`install.sh`).
3. **Bump the pins** in `values.yaml` (`operators.rhoai.channel` and `startingCSV`) and update
   `docs/versions.md` and `NOTICE` with the new guide commit.
4. **Test on a fresh cluster** (`./install.sh`, `./verify.sh`), then upgrade the apps on top
   (maas-pulse: `scripts/verify-deployment.sh` and the five scenes).
5. **Existing clusters:** re-run `./install.sh`. OLM ignores `startingCSV` after the first install;
   the pin is enforced by approval instead: install.sh approves only an InstallPlan that installs the
   new pinned CSV (for RHCL, together with nothing but RHCL's own operators), then waits until that
   CSV is the installed one. If OLM offers a different version than the pin, it stops and names it.
   Check `oc get csv -n redhat-ods-operator`.

After **any RHCL upgrade**, check that the Authorino serving certificate survived (see
troubleshooting); `./verify.sh` checks it.
