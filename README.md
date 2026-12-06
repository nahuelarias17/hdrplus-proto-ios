# HDR+ Proto (iOS)

Prototipo de cámara para iPhone con el núcleo de HDR+:

1. Ráfaga RAW.
2. Alineado.
3. Merge robusto.
4. Finish (denoise, tono y nitidez).

El código es propio. Se escribió a partir de los papers públicos de HDR+ y de los parámetros extraídos de GCam, documentados en `../../MAPA_PIPELINE.md`. No incluye código, modelos ni binarios de Google.

## Requisitos

- Una **Mac** con Xcode 15 o posterior. En Windows no se puede compilar para iOS.
- Un **iPhone con iOS 16 o posterior** que ofrezca RAW Bayer en la cámara principal. Desde el iPhone 12 todos lo ofrecen.
- Una cuenta de Apple (alcanza la gratuita) para firmar e instalar en tu propio teléfono.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), para generar el `.xcodeproj` desde `project.yml`.

## Generar y correr (en la Mac)

```sh
brew install xcodegen
```

```sh
cd gcam-ios/ios/HDRPlusProto
```

```sh
xcodegen generate
```

```sh
open HDRPlusProto.xcodeproj
```

En Xcode:
1. Elegí tu equipo en **Signing & Capabilities**.
2. Conectá el iPhone y apretá **Run**.

No funciona en el simulador, porque no tiene cámara.

## Sin Mac: compilar en GitHub e instalar desde Windows

1. **Compilar en la nube.**
   - El workflow `.github/workflows/build-ios.yml` corre en una Mac de GitHub Actions y genera un `.ipa` **sin firmar**.
   - Se dispara con cada push, o a mano desde la pestaña *Actions*.
   - El `.ipa` queda como artefacto del run: *HDRPlusProto-unsigned-ipa*.
   - Si la compilación falla, el log queda como artefacto *build-log*.
2. **Firmar e instalar desde Windows** con [Sideloadly](https://sideloadly.io):
   - Instalar iTunes (versión de apple.com, no la de la Microsoft Store), para que Windows reconozca el iPhone.
   - Conectar el iPhone por cable, abrir Sideloadly, arrastrar el `.ipa` y poner tu Apple ID.
   - Sideloadly lo firma con un certificado gratuito y lo instala.
   - En el iPhone, en *Ajustes → General → VPN y gestión de dispositivos*, confiar en el desarrollador.
   - En iOS 16 o posterior también hay que activar el **Modo de desarrollador**, en *Ajustes → Privacidad y seguridad*.
3. **Límites de la cuenta gratuita:** la app vence a los **7 días**; se reinstala con el mismo `.ipa`. Además hay un máximo de 3 apps propias a la vez.

**Minutos de Actions:** en un repo **privado**, el plan gratuito da 2000 minutos al mes, pero los de macOS cuentan ×10. Quedan unos 200 minutos reales, y cada build tarda unos 5–10. En un repo **público** no se cobran minutos.

## Modos (v2)

Los modos siguen el orden del carrusel de GCam:

| Modo | Qué hace |
|---|---|
| **Noche** | Night Sight a mano: 15 frames de hasta 250 ms. Si el teléfono está apoyado (el giroscopio no detecta movimiento), cambia solo a **Astro**: frames del máximo que permite el sensor (~1 s en iPhone), durante 1, 2 o 4 min. Además limpia los píxeles calientes. |
| **Retrato** | Ráfaga HDR+ de 6 frames. Después segmenta a la persona con Vision, realza la cara y desenfoca el fondo con bokeh de disco. |
| **Foto** | HDR+ con tono local (exposure fusion de 3 exposiciones sintéticas). |
| **Video** | Estabilización Estándar, Cinemática, Activa, Bloqueada o Apagada; 1080p o 4K; 24, 30 o 60 fps; HEVC. |

Los frames se fusionan a medida que llegan, así una toma astro de cientos de frames no se queda sin memoria.

## Qué hace cada parte

| Archivo | Etapa | De dónde salen los parámetros |
|---|---|---|
| `Camera/ExposurePlanner.swift` | Toma el TET del AE del visor, lo subexpone y lo reparte entre tiempo e ISO | `max_hdr_ratio` 9.8, `max_overall_gain` 102, `max_exposure_time_ms` 66.67 (MAPA 5.5/5.8) |
| `Camera/CameraController.swift` | Ráfaga RAW con bracketing manual, todos los frames iguales; encadena pedidos si iOS limita la cantidad por pedido | — |
| `Pipeline/RawDecoder.swift` | DNG → RGB lineal con `CIRAWFilter` (todo el "look" de Apple apagado) | — |
| `Pipeline/BaseFrameSelector.swift` | Frame base = el más nítido entre los primeros 4 | `num_base_frame_candidates` 4 |
| `Pipeline/Aligner.swift` + `align_tiles` | Pirámide de 4 niveles, tiles de 16, búsqueda ±4: L2 en los niveles gruesos y L1 en el fino | Paper HDR+; tile 16 de GCam |
| `merge_accumulate` | Merge por píxel: rechazo por diferencia medida en unidades de ruido, más un kernel gaussiano isotrópico | σ por SNR fusionada `{14.5→0.60, 29.5→0.42, 44→0.35}`, `SNR_merged = √N·SNR_base`, peso por frame con tope 50 (MAPA 5.7) |
| `denoise` | Bilateral luma (2 escalas) + croma, con el rango atado al modelo de ruido | Fuerzas y `revert_factor` de `luma_denoise_default` por SNR (MAPA 5.3/5.6) |
| `LocalToneMapper` + `fusion_*` | Tono local: 3 exposiciones sintéticas fusionadas con pirámides laplacianas | `hdr_raw.cc` de GCam (MAPA 5.11) |
| `hot_pixels` | Píxeles calientes en Noche y Astro | Regla del shader de GCam (MAPA 5.10) |
| `PortraitProcessor` + `portrait_finish` | Máscara de persona, realce de caras y bokeh | PortraitBrightening de GCam |
| `MotionMonitor` | Detección de trípode por giroscopio | `tripod_speed_rad_per_sec` (MAPA 5.10) |
| `sharpen` | Unsharp sobre luma con la curva por tramos de GCam (sin halos en bordes fuertes) | Tabla de sharpen `default` por SNR (MAPA 5.2/5.6) |

## Limitaciones conocidas (es un prototipo)

- **El merge es después del demosaico**, sobre RGB lineal de `CIRAWFilter`, no sobre el Bayer como en GCam. Es más simple, pero pierde algo de resolución y super-resolución.
- **El modelo de ruido es el de un sensor Pixel** (modelo "C" de GCam). Hay que calibrar el del iPhone: fotos RAW de un gris uniforme a varios ISO, y ajustar `k_s`, `o_s`, `k_r2` y `k_r` en `Tuning.swift`. Mientras tanto, el denoise y el rechazo del merge pueden quedar flojos o pasados según el ISO.
- **Astro no tiene todavía el segmentador de cielo**: el modelo TFLite de GCam va en el pack local, y oscurecer y limpiar el cielo es el paso siguiente.
- **Retrato sin profundidad:** solo desenfoca cuando detecta una persona.
- **No hay ZSL:** la ráfaga empieza al disparar, así que la latencia de captura es mayor que en un Pixel.
- **Memoria:** a 12 MP usa entre ~500 y 600 MB durante el proceso. Con 48 MP no entra; dejar la cámara en 12 MP.
- **No se compiló todavía:** se escribió en Windows, sin Xcode. Al primer build pueden aparecer errores menores de API o tipos.
