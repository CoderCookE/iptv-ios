# Podfile — CocoaPods dependencies for iptv-ios.
#
# MobileVLCKit provides the VLC player (see VlcPlayback.swift)
# for the formats AVPlayer can't decode: MKV, TS, AVI, MPEG
# and WEBM film sources, and live .ts channels. It is the one
# third-party dependency in the app, and it is iOS-only: the
# tvOS target gets no pod (TVVLCKit is a separate, later
# decision), and VLC code is compiled out on tvOS.
#
# Setup (once, on the Mac):  pod install
# From then on, open iptv-ios.xcworkspace — NOT the
# .xcodeproj — or the pod won't be linked.
#
# Podfile.lock is deliberately not committed (see .gitignore):
# this repository is built on one machine, and the lock would
# only add merge noise. Delete Pods/ and re-run pod install
# to rebuild the dependency from scratch.

platform :ios, '26.0'

target 'iptv-ios' do
  use_frameworks!

  pod 'MobileVLCKit', '~> 3.7'
end
