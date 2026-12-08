# Podfile — CocoaPods dependencies for iptv-ios.
#
# MobileVLCKit provides the VLC player on iOS (see
# VlcPlayback.swift) for the formats AVPlayer can't decode:
# MKV, TS, AVI, MPEG and WEBM film sources, and live .ts
# channels. TVVLCKit is the same library built for tvOS: it
# gives the Apple TV target the VLC live player for .ts
# channels (the TV app has no On Demand yet, so no film
# playback on tvOS). These are the only third-party
# dependencies in the app.
#
# Setup (once, on the Mac):  pod install
# From then on, open iptv-ios.xcworkspace — NOT the
# .xcodeproj — or the pods won't be linked.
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

target 'iptv-tv' do
  platform :tvos, '26.0'
  use_frameworks!

  pod 'TVVLCKit', '~> 3.7'
end
