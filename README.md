# BiliSubs

Live transcription and translation from the iPad microphone. iOS / iPadOS 18+.
Speech recognition is WhisperKit; translation is Apple's Translation framework, with
optional rewriting by Apple's on-device FoundationModels (iPadOS 26+).
Audio and text stay on the device. The internet is used to download models.

## Layout
    project.yml                    XcodeGen spec (single target)
    .github/workflows/build.yml    builds an unsigned IPA
    BiliSubs/                      app source
The old `Sources/` folder and `BiliSubs.zip` are not used by the build.

## Install
Download the BiliSubs-unsigned-ipa artifact and sign it with AltStore, SideStore or
Sideloadly.

## First run
1. Allow Microphone.
2. Wait for the speech model to download and prepare (keep the app open).
3. Tap the download button to get the translation languages.

## Using it with another app
Tap Start PiP, then open the other app and play its sound through the speaker.
The microphone cannot hear audio that goes to headphones.
