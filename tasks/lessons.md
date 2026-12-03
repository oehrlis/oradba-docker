# Lessons - oradba-docker

## 2026-12-03 - CI nach jedem Push lesen, Tool-Versionen pinnen

- Was: die Lint-CI war vom ersten Push an rot (6 Pushes, 2026-12-02/03), gemeldet hat es Stefan - nicht die
  Session. Ursache: hadolint-action v3.1.0 bringt hadolint 2.12.0 mit, das DL3006 auf `FROM ${OL_IMAGE}` meldet;
  lokal 2.15.1 ist sauber. Weil der Job beim ersten Fehler abbrach, liefen markdownlint und gitleaks nie
- Regel: nach jedem Push `gh run list -R <repo> --limit 1` bzw. `gh run watch --exit-status` und erst dann "gepusht"
  melden. CI-Werkzeuge auf die lokalen Versionen pinnen (Container/npx), `make lint-ci` vor dem Tag; Lint-Schritte
  mit `if: ${{ !cancelled() }}`, damit ein Fehler die anderen nicht verdeckt
- verify: `gh run list -R oehrlis/oradba-docker --limit 1 --json conclusion --jq '.[0].conclusion'` = success nach
  dem letzten Push einer Session
