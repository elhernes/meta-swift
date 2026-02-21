
add_swift_sdk_gen () {
  echo adding swift-sdk generator script
#  install -d ${D}${SDKPATHNATIVE}
#  install ${SWIFTBASE}/conf/files/generate-swift-sdk.sh ${D}${SDKPATHNATIVE}
  install -d ${SDK_OUTPUT}/${SDKPATH}
  install ${SWIFTBASE}/conf/files/generate-swift-sdk.sh ${SDK_OUTPUT}/${SDKPATH}
}

SDK_POSTPROCESS_COMMAND:prepend = "${@bb.utils.contains('SWIFT_SDK', '1', ' add_swift_sdk_gen ', '', d)}"

## addtask add_swift_sdk_gen after do_install before do_populate_sdk if ${@bb.data.getVar('SWIFT_SDK', d) == '1'}