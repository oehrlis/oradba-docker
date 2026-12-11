# odb_autoupgrade profile - Oracle Database 19c RU 19.32 on Linux ARM
# Previous RU for the image change test (make test-upgrade FROM_RU=19.32):
# RU, OJVM, OPatch and Data Pump bundle; no CSPU (the CSPU follows the current
# RU), no MRP on ARM.
AU_PROFILE_DESC="DB 19c RU 19.32 + OJVM + OPatch + DPBP, ARM.X64, base release from software/"
AU_PATCH=RU:19.32,OJVM:19.32,OPATCH,DPBP
AU_TARGET_VERSION=19
AU_PLATFORM=ARM.X64
AU_GOLD_IMAGE=NO
