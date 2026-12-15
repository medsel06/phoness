import Foundation
import Photos
import UIKit
import Vision

// Fotoğraf arşivi: bütün fotoğraf/videoların envanterini (ad, boyut, tarih) çıkarır, fotoğraflardaki yazıyı
// cihazda OCR ile okur ve sonucu Belgeler/arsiv altına yazar. Bilgisayar dosyaları kabloyla alır
// (UIFileSharingEnabled); metin köprüden geçmez. Silme: yalnız açık onayla, iOS kendi penceresini gösterir.
enum Arsiv {
    typealias Sorun = EkransizIs.Sorun

    private static let kilit = NSLock()
    nonisolated(unsafe) private static var d: [String: Any] = ["asama": "yok"]
    nonisolated(unsafe) private static var calisiyor = false
    nonisolated(unsafe) private static var durIstendi = false
    nonisolated(unsafe) private static var silme: [String: Any] = ["durum": "yok"]

    private static var klasor: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("arsiv", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private static func koy(_ yeni: [String: Any]) {
        kilit.lock()
        for (k, v) in yeni { d[k] = v }
        kilit.unlock()
    }

    private static func izinVar() throws {
        let izin = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if !(izin == .authorized) {
            throw Sorun(kod: 403, mesaj: "Fotoğraflar için TAM izin gerekli. iPhone'da Agent'ı açıp 'İzinleri ver'e basın.")
        }
    }

    // MARK: komutlar

    static func baslat(_ v: [String: Any]) throws -> [String: Any] {
        try izinVar()
        kilit.lock()
        let zaten = calisiyor
        if !zaten { calisiyor = true; durIstendi = false }
        kilit.unlock()
        if zaten { return durumOku() }
        if v["yeniden"] as? Bool ?? false {
            try? FileManager.default.removeItem(at: klasor.appendingPathComponent("yazi.jsonl"))
        }
        let yazi = v["yazi"] as? Bool ?? true
        let t = Thread {
            calis(yazi: yazi)
            kilit.lock(); calisiyor = false; kilit.unlock()
        }
        t.stackSize = 4 << 20
        t.qualityOfService = .utility
        t.start()
        return durumOku()
    }

    static func dur() -> [String: Any] {
        kilit.lock(); durIstendi = true; kilit.unlock()
        return durumOku()
    }

    static func durumOku() -> [String: Any] {
        kilit.lock()
        var s = d
        s["calisiyor"] = calisiyor
        kilit.unlock()
        for ad in ["envanter.jsonl", "yazi.jsonl"] {
            let yol = klasor.appendingPathComponent(ad).path
            let boyut = (try? FileManager.default.attributesOfItem(atPath: yol)[.size] as? NSNumber)?.intValue ?? 0
            s["dosya_" + ad] = boyut
        }
        return s
    }

    // Yedek yol: dosyayı kablo yerine köprüden parça parça okumak için.
    static func parca(_ v: [String: Any]) throws -> [String: Any] {
        let ad = (v["dosya"] as? String) == "yazi" ? "yazi.jsonl" : "envanter.jsonl"
        let atla = max(v["atla"] as? Int ?? 0, 0)
        let adet = min(max(v["adet"] as? Int ?? 100, 1), 300)
        guard let metin = try? String(contentsOf: klasor.appendingPathComponent(ad), encoding: .utf8) else {
            throw Sorun(kod: 404, mesaj: "\(ad) henüz yok")
        }
        let satirlar = metin.split(separator: "\n")
        let son = min(atla + adet, satirlar.count)
        let dilim = atla < son ? satirlar[atla..<son].map(String.init) : []
        return ["toplam": satirlar.count, "satirlar": dilim]
    }

    // MARK: envanter + yazı okuma (kendi iş parçacığında, baştan sona senkron)

    private static func durMu() -> Bool {
        kilit.lock(); defer { kilit.unlock() }
        return durIstendi
    }

    private static func kvc(_ o: NSObject, _ anahtar: String) -> Any? {
        o.responds(to: NSSelectorFromString(anahtar)) ? o.value(forKey: anahtar) : nil
    }

    private static func satir(_ a: PHAsset) -> [String: Any] {
        var toplam: Int64 = 0
        var asil: Int64 = 0
        var oad = ""
        var yerel = -1
        for k in PHAssetResource.assetResources(for: a) {
            let b = (kvc(k, "fileSize") as? NSNumber)?.int64Value ?? 0
            toplam += b
            let asilMi = k.type == .photo || k.type == .video
            if asilMi || oad.isEmpty {
                oad = k.originalFilename
                asil = b
                if let y = kvc(k, "locallyAvailable") as? NSNumber { yerel = y.boolValue ? 1 : 0 }
            }
        }
        return [
            "k": a.localIdentifier,
            "t": a.mediaType == .video ? "v" : (a.mediaType == .image ? "f" : "d"),
            "ad": (kvc(a, "filename") as? String) ?? "",
            "dz": (kvc(a, "directory") as? String) ?? "",
            "oad": oad,
            "b": toplam,
            "ab": asil,
            "y": yerel,
            "tarih": a.creationDate.map { EkransizIs.iso($0) } ?? "",
            "w": a.pixelWidth,
            "h": a.pixelHeight,
            "e": a.mediaSubtypes.contains(.photoScreenshot) ? 1 : 0,
            "sure": Int(a.duration.rounded()),
            "fav": a.isFavorite ? 1 : 0,
        ]
    }

    private static func calis(yazi: Bool) {
        koy(["asama": "envanter", "basladi": EkransizIs.iso(Date()), "hata": "", "yazi_okunan": 0, "yazi_toplam": 0])
        let secenek = PHFetchOptions()
        secenek.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let hepsi = PHAsset.fetchAssets(with: secenek)
        let toplam = hepsi.count
        var foto = 0, video = 0, ekran = 0, bulutta = 0
        var fotoBoyut: Int64 = 0, videoBoyut: Int64 = 0
        var cikti = Data()
        for i in 0..<toplam {
            if durMu() { koy(["asama": "durduruldu"]); return }
            autoreleasepool {
                let a = hepsi.object(at: i)
                let s = satir(a)
                let b = (s["b"] as? Int64) ?? 0
                if a.mediaType == .video { video += 1; videoBoyut += b } else { foto += 1; fotoBoyut += b }
                if (s["e"] as? Int) == 1 { ekran += 1 }
                if (s["y"] as? Int) == 0 { bulutta += 1 }
                if let j = try? JSONSerialization.data(withJSONObject: s) {
                    cikti.append(j)
                    cikti.append(0x0A)
                }
            }
            if i % 500 == 0 || i == toplam - 1 {
                koy(["toplam": toplam, "envanter_okunan": i + 1, "foto": foto, "video": video, "ekran_goruntusu": ekran,
                     "yalniz_bulutta": bulutta, "foto_bayt": fotoBoyut, "video_bayt": videoBoyut])
            }
        }
        do {
            try cikti.write(to: klasor.appendingPathComponent("envanter.jsonl"), options: .atomic)
        } catch {
            koy(["asama": "hata", "hata": "envanter yazılamadı: \(error.localizedDescription)"])
            return
        }
        guard yazi else { koy(["asama": "bitti", "bitti": EkransizIs.iso(Date())]); return }

        // yazı okuma: kaldığı yerden sürer
        koy(["asama": "yazi", "yazi_toplam": foto])
        let yol = klasor.appendingPathComponent("yazi.jsonl")
        var yapilan = Set<String>()
        if let eski = try? String(contentsOf: yol, encoding: .utf8) {
            for l in eski.split(separator: "\n") {
                if let o = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any],
                   let k = o["k"] as? String {
                    yapilan.insert(k)
                }
            }
        } else {
            FileManager.default.createFile(atPath: yol.path, contents: nil)
        }
        guard let fh = try? FileHandle(forWritingTo: yol) else {
            koy(["asama": "hata", "hata": "yazi.jsonl açılamadı"])
            return
        }
        defer { try? fh.close() }
        fh.seekToEndOfFile()
        var okunan = yapilan.count
        var yazili = 0, acilamayan = 0
        for i in 0..<toplam {
            if durMu() { koy(["asama": "durduruldu", "yazi_okunan": okunan]); return }
            autoreleasepool {
                let a = hepsi.object(at: i)
                guard a.mediaType == .image, !yapilan.contains(a.localIdentifier) else { return }
                var kayit: [String: Any] = ["k": a.localIdentifier]
                if let cg = goruntu(a) {
                    let satirlar = yaziOku(cg)
                    kayit["y"] = satirlar
                    if satirlar.count >= 5 { yazili += 1 }
                } else {
                    kayit["y"] = [String]()
                    kayit["x"] = 1
                    acilamayan += 1
                }
                if let j = try? JSONSerialization.data(withJSONObject: kayit) {
                    fh.write(j)
                    fh.write(Data([0x0A]))
                }
                okunan += 1
                if okunan % 20 == 0 {
                    koy(["yazi_okunan": okunan, "yazili_bu_tur": yazili, "acilamayan": acilamayan,
                         "son": EkransizIs.iso(Date())])
                }
            }
        }
        koy(["asama": "bitti", "yazi_okunan": okunan, "yazili_bu_tur": yazili, "acilamayan": acilamayan,
             "bitti": EkransizIs.iso(Date())])
    }

    // Önce telefondaki kopyayı dener (hızlı); yoksa iCloud'dan indirmeyi 25 sn bekler.
    private static func goruntu(_ a: PHAsset) -> CGImage? {
        let hedef = CGSize(width: 1600, height: 1600)
        let yerel = PHImageRequestOptions()
        yerel.deliveryMode = .highQualityFormat
        yerel.isNetworkAccessAllowed = false
        yerel.isSynchronous = true
        yerel.resizeMode = .fast
        var sonuc: CGImage?
        PHImageManager.default().requestImage(for: a, targetSize: hedef, contentMode: .aspectFit, options: yerel) { img, _ in
            sonuc = img?.cgImage
        }
        if sonuc != nil { return sonuc }

        let uzak = PHImageRequestOptions()
        uzak.deliveryMode = .highQualityFormat
        uzak.isNetworkAccessAllowed = true
        uzak.isSynchronous = false
        uzak.resizeMode = .fast
        let bekle = DispatchSemaphore(value: 0)
        let kutu = NSLock()
        var gelen: CGImage?
        let istek = PHImageManager.default().requestImage(for: a, targetSize: hedef, contentMode: .aspectFit, options: uzak) { img, bilgi in
            if (bilgi?[PHImageResultIsDegradedKey] as? Bool) == true { return }
            kutu.lock(); gelen = img?.cgImage; kutu.unlock()
            bekle.signal()
        }
        if bekle.wait(timeout: .now() + 25) == .timedOut {
            PHImageManager.default().cancelImageRequest(istek)
        }
        kutu.lock(); defer { kutu.unlock() }
        return gelen
    }

    private static func yaziOku(_ cg: CGImage) -> [String] {
        let istek = VNRecognizeTextRequest()
        istek.recognitionLevel = .accurate
        istek.usesLanguageCorrection = false
        istek.recognitionLanguages = ["tr-TR", "en-US"]
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        guard (try? handler.perform([istek])) != nil else { return [] }
        return (istek.results ?? []).prefix(150).compactMap { g in
            g.topCandidates(1).first.map { String($0.string.prefix(200)) }
        }
    }

    // MARK: silme (yalnız açık onayla; iOS kendi "Sil" penceresini gösterir, Agent önde olmalı)

    static func sil(_ v: [String: Any]) throws -> [String: Any] {
        try izinVar()
        guard (v["onay"] as? String) == "SIL" else {
            throw Sorun(kod: 400, mesaj: "onay='SIL' gerekli")
        }
        var kimlikler = v["kimlikler"] as? [String] ?? []
        if kimlikler.isEmpty {
            let yol = klasor.appendingPathComponent("silinecek.json")
            guard let veri = try? Data(contentsOf: yol),
                  let liste = (try? JSONSerialization.jsonObject(with: veri)) as? [String], !liste.isEmpty else {
                throw Sorun(kod: 404, mesaj: "silinecek.json yok ya da boş")
            }
            kimlikler = liste
        }
        kilit.lock()
        let suruyor = (silme["durum"] as? String) == "onay bekliyor"
        kilit.unlock()
        if suruyor { throw Sorun(kod: 409, mesaj: "önceki silme isteği telefonda onay bekliyor") }

        let bulunan = PHAsset.fetchAssets(withLocalIdentifiers: kimlikler, options: nil)
        let sayi = bulunan.count
        guard sayi > 0 else { throw Sorun(kod: 404, mesaj: "bu kimliklerle fotoğraf bulunamadı") }
        kilit.lock()
        silme = ["durum": "onay bekliyor", "istenen": kimlikler.count, "bulunan": sayi, "zaman": EkransizIs.iso(Date())]
        kilit.unlock()
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(bulunan)
        }, completionHandler: { tamam, hata in
            kilit.lock()
            silme["durum"] = tamam ? "silindi" : "silinmedi"
            silme["hata"] = hata?.localizedDescription ?? ""
            silme["bitti"] = EkransizIs.iso(Date())
            kilit.unlock()
            if tamam { try? FileManager.default.removeItem(at: klasor.appendingPathComponent("silinecek.json")) }
        })
        return ["durum": "onay bekliyor", "istenen": kimlikler.count, "bulunan": sayi]
    }

    static func silDurumu() -> [String: Any] {
        kilit.lock(); defer { kilit.unlock() }
        return silme
    }

    // MARK: dışa aktarma — fotoğraf/videonun ASLINI (iCloud'daysa indirerek) Belgeler/aktar'a yazar.
    // Bilgisayar dosyayı kabloyla alır, boyutu ".tamam" dosyasındakiyle karşılaştırır ve dosyayı siler;
    // ".tamam" işareti kalır, böylece yeniden başlatınca aynı öğe tekrar indirilmez. Telefonda hiçbir şeyi silmez.

    nonisolated(unsafe) private static var aktar: [String: Any] = ["durum": "yok"]
    nonisolated(unsafe) private static var aktarCalisiyor = false
    nonisolated(unsafe) private static var aktarDurIstendi = false

    private static var aktarKlasor: URL {
        let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("aktar", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private static func aktarKoy(_ yeni: [String: Any]) {
        kilit.lock()
        for (k, v) in yeni { aktar[k] = v }
        kilit.unlock()
    }

    static func aktarBaslat(_ v: [String: Any]) throws -> [String: Any] {
        try izinVar()
        var kimlikler = v["kimlikler"] as? [String] ?? []
        if kimlikler.isEmpty {
            let yol = klasor.appendingPathComponent("aktarilacak.json")
            guard let veri = try? Data(contentsOf: yol),
                  let liste = (try? JSONSerialization.jsonObject(with: veri)) as? [String], !liste.isEmpty else {
                throw Sorun(kod: 404, mesaj: "aktarilacak.json yok ya da boş")
            }
            kimlikler = liste
        }
        kilit.lock()
        if aktarCalisiyor {
            kilit.unlock()
            return aktarDurumu()
        }
        aktarCalisiyor = true
        aktarDurIstendi = false
        aktar = ["durum": "çalışıyor", "toplam": kimlikler.count, "tamam": 0, "atlanan": 0, "hata": 0,
                 "bayt": 0, "baslangic": EkransizIs.iso(Date())]
        kilit.unlock()
        let is_ = Thread { aktarCalis(kimlikler) }
        is_.qualityOfService = .utility
        is_.start()
        return aktarDurumu()
    }

    static func aktarDur() -> [String: Any] {
        kilit.lock(); aktarDurIstendi = true; kilit.unlock()
        return aktarDurumu()
    }

    static func aktarDurumu() -> [String: Any] {
        kilit.lock(); defer { kilit.unlock() }
        var d = aktar
        d["calisiyor"] = aktarCalisiyor
        return d
    }

    private static func guvenliAd(_ s: String) -> String {
        String(s.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" ? $0 : "_" })
    }

    private static func aktarCalis(_ kimlikler: [String]) {
        defer {
            kilit.lock()
            aktarCalisiyor = false
            if (aktar["durum"] as? String) == "çalışıyor" { aktar["durum"] = aktarDurIstendi ? "durduruldu" : "bitti" }
            aktar["bitis"] = EkransizIs.iso(Date())
            kilit.unlock()
        }
        var harita: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: kimlikler, options: nil).enumerateObjects { a, _, _ in
            harita[a.localIdentifier] = a
        }
        var tamam = 0, atlanan = 0, hata = 0
        var bayt: Int64 = 0
        var hatalar: [[String: String]] = []
        let fm = FileManager.default
        for k in kimlikler {
            kilit.lock(); let dur = aktarDurIstendi; kilit.unlock()
            if dur { break }
            guard let a = harita[k] else {
                hata += 1; hatalar.append(["k": k, "h": "öğe bulunamadı"])
                aktarKoy(["hata": hata, "hatalar": Array(hatalar.suffix(50))])
                continue
            }
            let kaynaklar = PHAssetResource.assetResources(for: a)
            let tur: PHAssetResourceType = a.mediaType == .video ? .video : .photo
            guard let r = kaynaklar.first(where: { $0.type == tur }) ?? kaynaklar.first else {
                hata += 1; hatalar.append(["k": k, "h": "dosya kaynağı yok"])
                aktarKoy(["hata": hata, "hatalar": Array(hatalar.suffix(50))])
                continue
            }
            let ad = guvenliAd(k) + "__" + guvenliAd(r.originalFilename)
            let hedef = aktarKlasor.appendingPathComponent(ad)
            let isaret = aktarKlasor.appendingPathComponent(ad + ".tamam")
            if fm.fileExists(atPath: isaret.path) { atlanan += 1; aktarKoy(["atlanan": atlanan]); continue }
            try? fm.removeItem(at: hedef)
            aktarKoy(["simdiki": r.originalFilename])
            let secenek = PHAssetResourceRequestOptions()
            secenek.isNetworkAccessAllowed = true
            let bekle = DispatchSemaphore(value: 0)
            var hataMetni: String?
            PHAssetResourceManager.default().writeData(for: r, toFile: hedef, options: secenek) { err in
                hataMetni = err?.localizedDescription
                bekle.signal()
            }
            if bekle.wait(timeout: .now() + 3600) == .timedOut {
                hata += 1; hatalar.append(["k": k, "h": "1 saatte inmedi"])
            } else if let h = hataMetni {
                hata += 1; hatalar.append(["k": k, "h": h])
                try? fm.removeItem(at: hedef)
            } else {
                let boy = ((try? fm.attributesOfItem(atPath: hedef.path))?[.size] as? NSNumber)?.int64Value ?? 0
                try? Data(String(boy).utf8).write(to: isaret)
                tamam += 1
                bayt += boy
            }
            aktarKoy(["tamam": tamam, "hata": hata, "bayt": bayt, "hatalar": Array(hatalar.suffix(50))])
        }
    }
}
