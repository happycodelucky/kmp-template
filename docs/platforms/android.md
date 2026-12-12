---
title: Android
---

# Android

Android application `Context` capture is provided by
[`com.happycodelucky.appcontext:appcontext`](https://github.com/happycodelucky/appcontext-kmp),
which registers a single shared `AppContextInitializer` with
[androidx.startup](https://developer.android.com/topic/libraries/app-startup).
Singletons and zero-argument factories read `AppContext.context` (or
`AppContext.application`) automatically, while non-singleton objects can also
expose explicit `Context` factories when callers want to supply a specific
`Context`.

If your app disables `InitializationProvider`, initialize `AppContext` once in
`Application.onCreate()` before using any library that reads it:

```kotlin
import com.happycodelucky.appcontext.AppContext

AppContext.install(applicationContext)
```

TODO: document anything Android consumers need beyond the dependency.

If the library does networking, note any required permissions (e.g.
`INTERNET`, `ACCESS_NETWORK_STATE`) and — for multicast/SSDP-style discovery —
acquiring a `WifiManager.MulticastLock` so the OS doesn't filter multicast
packets. Mention the minimum supported `minSdk` and any runtime permissions the
host app must request.
