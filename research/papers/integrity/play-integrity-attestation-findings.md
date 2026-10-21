# Play Integrity / remote attestation research notes

Research date: 2026-10-15. Scope: a proposed Apple-Silicon Android gaming VM on a Mac, with guest root and unrestricted process-memory reading required during the same play session. The notes intentionally separate (a) an emulator we can build and control, (b) an attestation chain we can define for our own service, and (c) a Google-trusted device or Play Games verdict that is controlled by Google/OEMs.

## Direct conclusion

The combined promise “persistent root + unrestricted process-memory reading in the same live session + guaranteed Google `MEETS_DEVICE_INTEGRITY` or `MEETS_STRONG_INTEGRITY`” is not a supported capability we can honestly offer. Current Google documentation defines the default device verdict as empty when the environment shows system compromise/root or is an emulator that does not pass Google checks. On Android 13+, `MEETS_DEVICE_INTEGRITY` additionally requires hardware-backed proof that the bootloader is locked and that a certified manufacturer image is loaded. `MEETS_STRONG_INTEGRITY` builds on this and adds recent updates. Choosing a Pixel/Samsung model string cannot create the manufacturer root-of-trust, Google attestation key, or Play certification.

The one documented virtual-device exception is `MEETS_VIRTUAL_INTEGRITY`, but Google scopes it to games released on Google Play Games on PC. Google describes it as a Google Play Games on PC environment with Google Play services that passes the platform's checks; it is not a generic emulator entitlement. The Google Play Games developer emulator is explicitly documented as not returning this label. The official consumer/developer route is Windows/Hyper-V, not a public Apple-Silicon macOS route. There is no public Google-supported way to make a third-party Mac emulator receive this label.

We can still build a coherent, high-performance controlled emulator with root, host-side VMI or guest privileged memory inspection, model/device profiles, Play services where licensing permits, and a local attestation service for our own backend. That is useful for authorized testing and debugging. It should be labelled as “self-attested / emulator-controlled”; it must not be represented as equivalent to Google's hardware-backed verdict.

## Papers read

### 1. Symbolic Modelling of Remote Attestation Protocols for Device and App Integrity on Android

Abdulla Aldoseri, Tom Chothia, José Moreira-Sanchez, David Oswald. ASIA CCS '23, 2023, pp. 218–231. ACM DOI: [10.1145/3579856.3582812](https://doi.org/10.1145/3579856.3582812). Author version: [PDF](https://research.birmingham.ac.uk/files/187057937/Symbolic_verification_for_device_and_application_integrity_remote_attestation_protocols_on_Android.pdf) (the accessible author PDF was read locally).

Read in full: abstract/introduction; §2 Android background (verified boot, root and attestation); §3 related work; §4 attacker model; §5 formal models for Samsung Knox V2/V3, SafetyNet and Android Key Attestation; §5.4–§5.5 measurements and security properties; §6 discussion/results; §7 code-protection use case; §8 attested key exchange; §9 conclusion.

Core claims and limits:

* Software root checks and local heuristics are bypassable. Hardware-backed remote attestation is stronger only under the assumed trusted hardware, boot chain, key provisioning, freshness and verifier assumptions.
* The model found a relay/freshness weakness in older Knox V2: a rooted/arbitrary device could relay a valid attestation produced by an unrooted device because the evidence did not bind enough application context. The authors note Samsung's V2 deprecation/fix context; this is an old protocol result, not a current emulator recipe.
* The analysed Android Key Attestation usage lacked a freshness challenge in the certificate workflow. The authors reported this to Google in 2021; a server-generated challenge passed through `setAttestationChallenge` is the relevant mitigation. This is a protocol-integration lesson, not a way to forge Google's root.
* Their attacker model explicitly does not model runtime rooting, kernel exploits or key extraction. They state that a runtime compromise can break the guarantees and that continuous/stronger checks are needed. Thus the paper does not establish that root plus live memory inspection can coexist with a valid attested state.
* Under the paper's assumptions, hardware-backed SafetyNet and Knox V3 satisfy the model's main properties; this is conditional formal modelling, not a universal impossibility theorem.

Design implication: make the server own the freshness challenge and bind it to the exact request; treat the OS/TEE and verifier as trust boundaries. A local debug/root facility is, by this model, a privileged attacker with respect to the guest. It cannot be described as an attested clean device merely because the UI says a device model is Pixel or Samsung.

### 2. Fides: Unleashing the Full Potential of Remote Attestation

Bernd Prünster, Gerald Palfinger, Christian Paul Kollmann. ICETE/SECRYPT 2019, pp. 314–321. DOI: [10.5220/0008121003140321](https://doi.org/10.5220/0008121003140321). [Publisher record](https://tugraz.elsevierpure.com/en/publications/fides-unleashing-the-full-potential-of-remote-attestation/) and full [PDF](https://www.scitepress.org/Papers/2019/81210/81210.pdf) (read locally).

Read in full: abstract/introduction; §2 Android security model (Keystore, StrongBox, root); §3 Android Key Attestation; §4 Fides system/security model, workflow, architecture and trust establishment; §5 related work; §6 conclusion.

Core claims and limits:

* Fides combines Android hardware-backed Key Attestation with mutual TLS. A server sends a fresh challenge; the client creates a non-exportable key; the attestation certificate binds the key to package/signature, bootloader state, OS/patch state and security level; the resulting key is used as a client certificate.
* The design can reject a modified/unverified boot state and root-hiding attempts on physical devices under its assumed hardware root, Google attestation chain and secure boot/TEE model.
* It is a 2019 design, before Play Integrity, and assumes physical hardware and no runtime kernel/memory compromise. Its strong language is a claim under that security model, not evidence that a software emulator can obtain Google's attestation root.

Design implication: Fides is a good template for an **own-service** attestation channel for a controlled emulator, but the emulator would have its own trust root. It is not a legitimate route to Google `MEETS_DEVICE_INTEGRITY` and does not remove the root/memory conflict.

### 3. SafetyNOT: On the usage of the SafetyNet Attestation API in Android

Muhammad Ibrahim, Abdullah Imran, Antonio Bianchi. MobiSys 2021. ACM DOI: [10.1145/3458864.3466627](https://doi.org/10.1145/3458864.3466627). [Author PDF](https://www.cs.umd.edu/~mwh/papers/safetynot.pdf) (read locally).

Read in full: abstract/introduction; §2 background and attacker model; §3 SafetyNet flow; §4 all misuse classes; §5 methodology; §6 results; §7 case studies; §8 limitations; §9 related work; §11 conclusion.

Core claims and limits:

* In 163,773 APKs, 62 invoked SafetyNet and 21 changed behaviour based on it; none used the API fully correctly. Sixteen of nineteen behaviour-changing apps were bypassable in the study.
* Main mistakes were local-only validation, local nonce generation, incomplete JWS checking, wrong error handling and launch-only checks. The lesson is to verify remotely, bind a server challenge and avoid cached verdicts.
* SafetyNet is now deprecated/retired and this paper does not analyse modern Play Integrity hardware signals. It is evidence about integration failures, not a current bypass recipe.

Design implication: our own control plane should use server-side verification, request binding and fail-closed handling. We should not infer that a local result or a successfully generated token means a game backend will accept the environment.

### 4. Leveraging remote attestation APIs for secure image sharing in messaging apps

Joel Samper, Bernardo Ferreira. Cryptology ePrint Archive Report 2024/2057, revised 2025; extended version [ePrint page](https://eprint.iacr.org/2024/2057). Peer-reviewed short version: EDCC 2025, pp. 86–92, DOI [10.1109/EDCC66201.2025.00023](https://doi.org/10.1109/EDCC66201.2025.00023). The ePrint PDF endpoint returned 403 in this environment, so the ePrint metadata and indexed full-text excerpts were read; the EDCC DOI is the peer-reviewed record. The local note does not claim a complete local-PDF read for this item.

Read/examined: introduction and threat model; §II background (Play Integrity Classic and Standard and DeviceCheck); architecture/workflow; implementation/experimental latency; conclusion, using the indexed full text and publisher metadata. Do not inflate this to a complete local-PDF read.

Core claims and limits:

* The paper adds remote attestation to a messaging workflow so a server can release protected image material only after a Play Integrity/DeviceCheck result. It reports an average extra latency of about 3.8 s for sending and 4.5 s for receiving.
* The authors motivate the design with a rooted Android/Magisk/LSPosed/SnapEnhance attack on a messaging app. The attack is a motivating demonstration; it does not show that an arbitrary emulator can produce an accepted Play Integrity verdict.
* The architecture depends on a trusted remote verifier and on correctly binding a fresh request. It assumes a trusted messaging app/server and does not claim that a local root/debug facility should remain invisible to Google's attester.

Design implication: a backend can make authorization depend on attestation, but the emulator builder does not control that acceptance decision. The measurement supports budgeting attestation latency, not bypassing the attester.

### 5. AttestLens: A Large-Scale Measurement of Play Integrity Adoption in Android Apps

Collin MacDonald, Stephen Herwig. Proceedings of the 19th ACM Conference on Security and Privacy in Wireless and Mobile Networks (WiSec '26), 2026, pp. 151–162. DOI: [10.1145/3765613.3811674](https://doi.org/10.1145/3765613.3811674). Author metadata: [collin-macdonald.com](https://collin-macdonald.com/). The [author-hosted PDF](https://vsgc.odu.edu/wp-content/uploads/2026/04/MacDonald_Collin_Paper.pdf) was downloaded and read locally.

Read the full available 10-page VSGC-formatted abbreviated author report: abstract/introduction; §2 background on SafetyNet and Play Integrity; §3 dataset and static-marker methodology; §4 adoption analysis; §4.3 factors; §4.4 longitudinal government migration; §5 code-level usage; §6 conclusion. The full published WiSec version was not read. The abbreviated report says related work, defence-in-depth, implications and future-work sections are omitted.

Core claims:

* Static analysis of 125,421 APKs from AndroZoo (April 2025), across popular, banking, crypto, government, gaming and random categories, found roughly 90% of apps in every category referenced neither SafetyNet nor Play Integrity. Fewer than 5% of sampled games referenced either framework.
* Among 6,281 apps invoking Play Integrity, most usage involved third-party packages; Classic API usage dominated and Standard-only invocation was rare. Most invoking apps paired attestation with additional defences.
* Only 9 government apps in the longitudinal sample migrated from SafetyNet to Play Integrity; many old apps retained references to the deprecated API. Static references do not prove runtime enforcement.

Limits: the dataset is Google Play-oriented, static, and sampled; it does not establish whether Liên Quân Mobile VN invokes or enforces Play Integrity. It also cannot infer verdict acceptance from an APK string. We need runtime/static evidence before claiming that this particular game uses Play Integrity.

Design implication: Play Integrity may be absent from a given game, but that does not make a rooted emulator safe: games can use proprietary anti-cheat, server telemetry, emulator detection, or policy enforcement. The API is an important trust boundary only when the game backend actually invokes and enforces it.

### 6. Platform Attestation in Consumer Devices (survey; useful but not counted as a primary experimental paper)

Arto Niemi, Vijayanand Nayani, Mariam Moustafa, Jan-Erik Ekberg. 33rd Conference on Open Innovations Association (FRUCT), 2023, pp. 198–209. DOI: [10.23919/FRUCT58615.2023.10142995](https://doi.org/10.23919/FRUCT58615.2023.10142995). [Searchable publisher/record](https://ieeexplore.ieee.org/document/10142995). The FRUCT PDF URL was unavailable (404); the full relevant sections were read from the indexed text.

Read/examined: trust-model definitions; platform survey sections for Android Play Integrity, Samsung Knox, Windows DHA, Huawei SysIntegrity and Apple App Attest/DeviceCheck; comparison tables; conclusion.

Core claim useful here: Play Integrity combines TEE/secure-storage-backed key material with runtime/REE evidence and an outsourced Google verifier; the verifier's internal details are not public. This is a survey, not a proof that a particular emulator passes.

## Official current trust-chain facts

* Google [Play Integrity verdicts](https://developer.android.com/google/play/integrity/verdicts) currently defines `MEETS_DEVICE_INTEGRITY` as a genuine certified Android device; on Android 13+, it includes hardware-backed proof of a locked bootloader and certified manufacturer image. The same page says the device verdict is blank when the environment shows system compromise/root or is an emulator that fails Google's checks.
* The optional `MEETS_STRONG_INTEGRITY` requires `MEETS_DEVICE_INTEGRITY` and, on Android 13+, recent security updates for all partitions. `MEETS_BASIC_INTEGRITY` is weaker and may allow an unlocked/unverified device, but it does not turn into a clean certified device verdict and still depends on Google's root of trust on Android 13+.
* The same official page defines `MEETS_VIRTUAL_INTEGRITY` only for an app released to Google Play Games for PC. The [Play Games PC integrity page](https://developer.android.com/games/playgames/integrity) says it is currently limited to Google Play Games on PC. The [developer emulator page](https://developer.android.com/games/playgames/emulator) explicitly says that its configurable/debuggable emulator does **not** return `MEETS_VIRTUAL_INTEGRITY`, and requires Hyper-V. The [consumer requirements](https://support.google.com/googleplay/answer/11358071) are Windows requirements. This is a special Google-controlled platform path, not a public Mac emulator API.
* Google [Play Protect certification troubleshooting](https://support.google.com/googleplay/answer/7165974) lists unlocked bootloader, rooted device and modified OS as common certification failures and instructs users to unroot, restore the original manufacturer-signed build and lock the bootloader. This directly conflicts with persistent guest root and unrestricted memory tooling in the same session.
* Google [Play Integrity setup](https://developer.android.com/google/play/integrity/setup) currently lists Play Integrity library `1.6.0`; default quotas are 10,000 requests/day, and quota increases depend on eligibility and Play availability. The [terms/data-safety page](https://developer.android.com/google/play/integrity/terms) says eligibility can change, Google may remove features/reduce quota, and data includes app metadata, Play licensing, a key-attestation certificate and a Google Play Services device-attestation token.
* Google [hardware-backed key attestation](https://developer.android.com/privacy-and-security/security-key-attestation) says production verification should anchor the certificate chain at a Google attestation root and that, absent that root, Google makes no claim that the hardware is secure. A software emulator can implement an API surface and sign its own chain, but it cannot create a Google-trusted manufacturer root/key by setting `Build.MODEL` or a fingerprint.
* AOSP [Key and ID attestation](https://source.android.com/docs/security/features/keystore/attestation) exposes the relevant `RootOfTrust` fields (`verifiedBootKey`, `deviceLocked`, `verifiedBootState`, `verifiedBootHash`) and hardware/software security levels. These are measurements and claims made by a device's secure boot/KeyMint chain, not cosmetic properties.

## AVF/pKVM/DICE: legitimate third-party Mac route?

No public Google-supported route was found that maps AVF/DICE attestation on a Mac into Play Integrity's `MEETS_DEVICE_INTEGRITY` or `MEETS_VIRTUAL_INTEGRITY`.

The official [AVF overview](https://source.android.com/docs/core/virtualization) describes AVF as Android's secure/private execution framework, with a reference implementation limited to ARM64 devices. It relies on Android's GKI, bootloader, pKVM and `pvmfw`; the fact that an M3 is ARM64 is insufficient because macOS is not an Android OEM boot/KeyMint/Google-certified root.

The official [AVF security model](https://source.android.com/docs/core/virtualization/security) is deliberately the opposite of unrestricted host memory inspection: pKVM tracks page ownership and keeps a protected VM's memory private from the host and other VMs. It requires verified images and says DICE certificate chains/Compound Device Identifiers are derived for that particular pVM instance. [Microdroid](https://source.android.com/docs/core/virtualization/microdroid) receives a per-pVM sealing key and an attestation key that can sign evidence verifiably produced by that pVM; this attests a boot chain to a verifier designed for that AVF/DICE trust root, not automatically to Google Play Integrity.

Therefore:

* A protected VM can be used to build an **own-service** attested component with measured boot and DICE, provided it runs on a supported Android/pKVM device and the verifier trusts that chain.
* A host that is allowed to read every guest page defeats the confidentiality property that pKVM is designed to provide. A regular/unprotected VM or host VMI can satisfy debugging/memory analysis, but it is not a protected-pVM attestation path.
* Porting crosvm or using Apple's Hypervisor.framework on a Mac may yield a useful Android VM, but it does not give that VM Google's OEM hardware root, Google Play certification, or the Play Games PC `MEETS_VIRTUAL_INTEGRITY` contract.
* DICE certificates, a self-generated KeyMint chain, or a selected device model can prove facts to a verifier we control. They cannot be substituted for Google's trust anchors in a third-party game's backend.

## Architecture decision for the requested product

The honest capability boundary is:

| Capability | We can implement/control | External dependency / cannot promise |
|---|---|---|
| Apple-Silicon ARM64 Android VM, graphics/input, device profiles | Yes, subject to Android/GPU/engine compatibility | Per-game compatibility and publisher policy |
| Root in the guest, debug bridge, host VMI or process-memory reader | Yes for our controlled image; must be treated as a debug/analysis feature | Game anti-cheat may detect root, hooks, VMI or emulator |
| Local DICE/KeyMint-like attestation for our own service | Yes, with our own keys and verifier | Google will not treat our root as its attestation root |
| GMS/Play Store and licensing | Possible only within Google's licensing/certification terms and image constraints | Google device certification, Play licensing and quota/feature eligibility |
| `MEETS_DEVICE_INTEGRITY` / `MEETS_STRONG_INTEGRITY` while root+memory reader is active | No supported guarantee | Google/OEM hardware-backed boot state and remote verifier |
| `MEETS_VIRTUAL_INTEGRITY` on a generic Mac emulator | No public supported route found | Google Play Games on PC platform, current PC policy and game release eligibility |
| A particular game's acceptance (including Liên Quân) | Cannot control | Game backend, anti-cheat, account policy and publisher enforcement |

The practical product contract should therefore call the root+memory build an analysis/debug emulator and expose a live attestation status panel (`PLAY_RECOGNIZED`, licensing, device verdict, app-access-risk and Play Protect fields when available) without fabricating a pass. If the user's non-negotiable acceptance criterion is “Google's real-device trust while unrestricted root/memory access remains active,” the research found no supported implementation path to promise.
