RRECOMMENDS:${PN}:append = "${@bb.utils.contains('SWIFT_SDK', '1', ' swift-stdlib-dev swift-foundation-dev libdispatch-dev ', '', d)}"
