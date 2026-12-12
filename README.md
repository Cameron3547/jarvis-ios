# jarvis for iphone • 0.6 native prototype

use your current cloudflare deployment (0.5 or newer with /turn). this project is a separate voice client. no changes to the worker or cameraaccess. requires ios 16 or newer.

## windows to iphone
1. extract the zip. create a private github repository and upload the contents of the extracted folder. keep App/Jarvis.swift in its folder. codemagic.yaml, project.yml and build.sh must be at the repository root. never put your jarvis access key in the repository.
2. in codemagic add the repository as a new application using codemagic.yaml. check your remaining mac minutes and avoid paid builds if you have run out. start the Jarvis unsigned iPhone workflow. it generates an xcode project and uses the iphone device sdk. download Jarvis.ipa from artifacts. it must be signed before it runs.
3. on windows open sideloadly, connect and trust your iphone, select the device and drag Jarvis.ipa in. use your own apple account for signing. enable developer mode and trust your developer profile in iphone settings if required. renew free signing every seven days. keep the same signing identity. no apple credentials belong in this project or codemagic.
4. connect your glasses. tap test mic and speak. the four-second recording plays locally. confirm the mic and output labels show your glasses while active. if another headset wins, select your glasses in the mic list after the first test. if bluetooth is unavailable the app may use the phone speaker. check before discussing anything private.
5. enter your existing worker access key on the phone. save key is optional and uses the iphone keychain. rotate any previously exposed key before use. tap start. speak when listening appears. leave a short pause. try stopping and restarting twice. tap stop to end immediately. forget removes local key and conversation. the worker address is fixed in App/Jarvis.swift.
6. mac alternative: install xcodegen, run xcodegen generate in this folder and open Jarvis.xcodeproj. choose your team and a unique bundle id in signing settings, then run on your phone.

## scope
foreground only. the app keeps the screen awake during sessions. no background recording, camera, wake word, call controls or reminders UI. standard bluetooth hands-free audio may sound like a phone call. quiet speech or noise can affect the meter. 18 seconds without speech or 15 minutes total ends a session. audio is sent to your worker on pauses and at around 24 seconds. recent chat stays in memory and is sent with each turn. it may include nearby voices. the response uses draco or an iphone voice if the worker returns text alone. free cloudflare limits still apply. no app store signing or paid subscription configured.
