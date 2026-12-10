# Firstgram

**Turn the photo you have in mind into a shot you can actually take.**

Firstgram is an iPhone camera and photo inspiration app for people who want to take better photos together. One person can choose the look they want; the person holding the camera can see how to frame it before pressing the shutter.

## The three problems

1. **The photographer gets blamed for a bad photo.** They may be trying their best, but they cannot see the shot the other person imagined.
2. **The person being photographed feels bad about how they look.** An unflattering angle or framing can turn a good moment into a photo they do not want to keep.
3. **You arrive at a destination and do not know how to shoot.** The place is worth remembering, yet neither the pose nor the framing is obvious.

Firstgram gives both people a shared reference and visible guidance. It helps them choose a composition, adjust the subject's position and size in the frame, and take the photo they agreed on. It does not retouch anyone's appearance.

## Find a pose where you are

Map Explore connects places with photos taken there. Open a location, look through pose and framing ideas, and choose a reference before you start shooting. This turns “Where should I stand?” into a concrete example you can try.

![Map Explore showing photo and pose ideas at a location](assets/readme/map-explore.jpg)

## Follow the shot in the camera

Choose a reference from Map Explore, the feed, a bundled template, or your photo library. In the viewfinder, Firstgram shows the reference placement alongside the person in the live camera view. The photographer can adjust the angle, distance, framing, and optional zoom while the subject can see what the shot is aiming for. Capture when the composition feels right, instead of relying on repeated guesses and retakes.

![Camera view showing a reference photo and live framing guidance](assets/readme/camera-guidance.jpg)

## Keep finding ideas in the feed

The feed is a place to discover photo and pose ideas from other people. Location labels help connect a pose to its setting; a photo you like can become a reference for your own shot. The result can then inspire someone else's next photo.

![Photo feed showing pose inspiration and location labels](assets/readme/pose-feed.jpg)

## How the camera guidance works

- **On-device detection:** Apple's Vision framework detects people in the reference and live camera frames. The current camera implementation uses `VNDetectHumanRectanglesRequest` to find upper-body person regions.
- **Composition comparison:** Firstgram compares the person's relative position and size with the reference, then draws live and target guides over the viewfinder. A stable alignment state reduces flicker as the camera moves.
- **Human control:** The photographer decides when to capture. The app guides composition; it does not generate a photo or change a person's face or body.

The camera guidance runs on the iPhone. Its live camera frames are not uploaded for this feature.

## Try the released app

[Firstgram on the App Store](https://apps.apple.com/app/id6797576033) is the easiest way to try the complete iPhone experience. The public source snapshot below lets you inspect and run the camera experience separately.

## Run the camera experience

You need macOS with Xcode and an iPhone running iOS 17 or later. A physical iPhone is needed to try the camera and capture flow.

1. Open `FirstgramIOS.xcodeproj` in Xcode and select the `Firstgram` scheme.
2. Choose your Apple Development team in **Signing & Capabilities**.
3. Run the app on an iPhone and allow Camera access. Allow Photos add access when saving a photo.
4. Select a bundled reference or import one from Photos, then open the camera.

This `public` branch is a focused source snapshot. It includes the iOS app, Xcode project, relevant tests, and the assets needed for the camera experience. The Map Explore and feed screenshots show the full product experience; account and networked features require external services that are not configured in this branch. Service key fields in the included configuration are blank.

## Built with

Swift, SwiftUI, UIKit, AVFoundation, Apple Vision, Core Image, Photos and PhotosUI, and MapKit. The full product also uses Supabase for account and social features and RevenueCat for commerce.

## License and media

Source code and documentation are covered by the [MIT License](LICENSE). The screenshots and bundled images are not covered by the MIT License; please do not reuse them without permission.
