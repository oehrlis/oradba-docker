# Open work - oradba-docker

Plan and decisions: `oradba-labs/tasks/plan-oradba-docker.md`. Only open tasks; done work goes to the CHANGELOG.

## M1 / M2 - first image

- [-] 19c EE arm64 RU 19.33 home image: `make build` + `make test` green [P1]
- [ ] Runtime nach Oracle-Container-Muster (`runOracle.sh`, Hooks, Locks, Healthcheck, Stop) auf den
  oradba-Bausteinen [wartet: oradba] [P1]
- [ ] Engine-Workarounds entfernen, odb_autoupgrade-Fix-Release pinnen [wartet: odb_autoupgrade] [P1]
- [ ] `base19` in oradba-labs auf das Image umstellen, gruener Lauf (Neubau, Neustart, reset, verify),
  Image-Wechsel RU n -> n+1 mit automatischem datapatch [P1]
- [ ] Push nach OCIR (ACE-Tenant, Namespace nur lokal), Tag v0.1.0 [P2]

## Later

- [ ] 26ai EE/SE2 auf OL9 (ARM-Home-Verfuegbarkeit pruefen) [P2]
- [ ] amd64 und multi-platform; x86 ueber Gold Image statt Base-Zip [P2]
- [ ] SE2-Build pruefen (Edition per AutoUpgrade `home_settings.edition`) [P2]
- [ ] `make goldimage`: Gold Image aus dem Builder fuer OCI/Ansible, Ablage lokal oder Bucket [P3]
- [ ] Slim-Flavors (apex, ords, sqldeveloper ...) messen [P3]
