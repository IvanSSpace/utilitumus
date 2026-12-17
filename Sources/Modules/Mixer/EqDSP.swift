import Darwin

/// Десятиполосный эквалайзер одного тапа: полки по краям и восемь пиков между ними, формулы RBJ (Robert Bristow-Johnson,
/// «Cookbook formulae for audio EQ biquad filter coefficients»). Значения приходят только проверенными (`MixerEq.isValid`),
/// а `publish` всё равно зажимает их: в звуковой код чужое число не попадает ни при какой ошибке выше.
///
/// **Передача коэффициентов.** Тройной буфер: три заранее выделенных набора, у писателя свой, у читателя свой, третий лежит
/// в общем слове `exchange` вместе с признаком «свежий». Писатель (главный поток) заполняет свой набор целиком и меняет его
/// с общим атомарной заменой с барьером. Читатель в начале буфера, если признак стоит, так же меняет свой набор с общим.
/// Каждый читает и пишет только свой набор, поэтому половину чужой записи увидеть нельзя, и никто никого не ждёт. Два набора
/// здесь не годятся: вторая запись подряд пошла бы в набор, который читатель ещё читает. `Atomic` из Synchronization
/// требует macOS 15, поэтому замена через `OSAtomicCompareAndSwap32Barrier`: без блокировок и без аллокаций.
///
/// **Плавность.** Коэффициенты, предусиление и доля ограничителя идут к новому набору каждый кадр, одним полюсом с постоянной
/// 5 мс. Устойчивые наборы биквада образуют выпуклую область, поэтому промежуточный набор тоже устойчив. Форма прямая (DF1):
/// в её памяти входы и выходы, а не величины, зависящие от коэффициентов, поэтому при движении коэффициентов скачка нет.
///
/// **Обход.** Цель ровная и переход закончен: `begin` вернёт false, фильтры не вызываются вообще, а история обнулена.
/// На 0 дБ фильтр математически единичный, поэтому граница переключения не слышна.
///
/// **Порядок в тракте.** вход → предусиление → полосы → ограничитель → громкость → выход. Эквалайзер до громкости: тембр и
/// срабатывание ограничителя не зависят от положения ползунка, а громкость не больше 1 не выводит за предел. Пик входа
/// считается по сырому входу, пик выхода по тому, что ушло на устройство.
///
/// Всё считается в Double: у полки 60 Гц при 96 кГц полюса почти на единичной окружности, Float там шумит.
/// Структура из одних указателей: копируется в блок IOProc без подсчёта ссылок.
struct EqEngine {
    /// Каналов с историей. Шире не бывает на обычных выводах; лишние каналы идут без эквалайзера, см. `ProcessTap.render`.
    static var maxChannels: Int { 16 }
    private static var bands: Int { 10 }
    private static var stageSize: Int { 5 }

    // Раскладка набора: коэффициенты b0 b1 b2 a1 a2 всех полос, дальше предусиление, доля ограничителя,
    // параметры эффектов (лимитер, высота тона, реверберация), шаг сглаживания, номер формата.
    private static var preamp: Int { 50 }
    private static var limiterShare: Int { 51 }
    private static var manualLimiterMix: Int { 52 }
    private static var manualLimiterThreshold: Int { 53 }
    private static var manualLimiterRelease: Int { 54 }
    private static var pitchRatio: Int { 55 }
    private static var pitchMix: Int { 56 }
    private static var reverbMix: Int { 57 }
    private static var reverbFeedback: Int { 58 }
    private static var reverbDamp: Int { 59 }
    /// Сколько значений набора идут плавно.
    private static var smoothed: Int { 60 }
    private static var smoothStep: Int { 60 }
    private static var formatEpoch: Int { 61 }
    static var setSize: Int { 62 }
    static var historyPerChannel: Int { 40 }
    static var historySize: Int { maxChannels * historyPerChannel }

    private static var pitchBufSize: Int { 2048 }
    private static var pitchBufMask: Int { 2047 }
    private static var pitchWindow: Int { 1024 }
    private static var reverbPerChannel: Int { 7000 }
    private static var reverbBufSize: Int { maxChannels * reverbPerChannel }

    private static var freshBit: Int32 { 4 }
    private static var settled: Double { 1e-7 }
    /// Меньше этого в истории и на выходе становится нулём: денормалы не успевают появиться (около −500 дБ).
    private static var silence: Double { 1e-25 }
    /// Порог ограничителя, −1 дБ: ниже него звук не меняется.
    private static var limiterKnee: Double { 0.891 }

    /// Три набора подряд. Чей какой, знают `writer`, `reader[0]` и `exchange`.
    let sets: UnsafeMutablePointer<Double>
    private let exchange: UnsafeMutablePointer<Int32>
    /// Номер набора писателя. Меняет только главный поток.
    private let writer: UnsafeMutablePointer<Int32>
    /// Поля читателя: 0 — номер его набора, 1 — число каналов прошлого буфера, 2 — идёт переход.
    private let reader: UnsafeMutablePointer<Int>
    /// Живые значения: первые `smoothed` из набора; последним идёт номер формата, который видел читатель.
    let current: UnsafeMutablePointer<Double>
    /// История: на канал и полосу x1 x2 y1 y2.
    let history: UnsafeMutablePointer<Double>
    /// Писатель: 0 — частота, 1 — номер формата.
    private let writerFormat: UnsafeMutablePointer<Double>
    /// Огибающая ручного лимитера на канал.
    private let limiterEnv: UnsafeMutablePointer<Double>
    /// Кольцевые буферы и состояние сдвига высоты тона на канал.
    private let pitchBuf: UnsafeMutablePointer<Double>
    private let pitchWrite: UnsafeMutablePointer<Int>
    private let pitchPhase: UnsafeMutablePointer<Double>
    /// Буферы и состояние реверберации (4 гребенчатых + 2 всепропускающих на канал).
    private let reverbBuf: UnsafeMutablePointer<Double>
    private let reverbIdx: UnsafeMutablePointer<Int>
    private let reverbFilt: UnsafeMutablePointer<Double>

    init() {
        sets = .allocate(capacity: Self.setSize * 3)
        exchange = .allocate(capacity: 1)
        writer = .allocate(capacity: 1)
        reader = .allocate(capacity: 3)
        current = .allocate(capacity: Self.setSize)
        history = .allocate(capacity: Self.historySize)
        writerFormat = .allocate(capacity: 2)
        limiterEnv = .allocate(capacity: Self.maxChannels)
        pitchBuf = .allocate(capacity: Self.maxChannels * Self.pitchBufSize)
        pitchWrite = .allocate(capacity: Self.maxChannels)
        pitchPhase = .allocate(capacity: Self.maxChannels)
        reverbBuf = .allocate(capacity: Self.reverbBufSize)
        reverbIdx = .allocate(capacity: Self.maxChannels * 6)
        reverbFilt = .allocate(capacity: Self.maxChannels * 4)
        writer.pointee = 0
        exchange.pointee = 1
        reader[0] = 2
        reader[1] = 0
        reader[2] = 0
        writerFormat[0] = 0
        writerFormat[1] = 0
        history.initialize(repeating: 0, count: Self.historySize)
        limiterEnv.initialize(repeating: 1, count: Self.maxChannels)
        pitchBuf.initialize(repeating: 0, count: Self.maxChannels * Self.pitchBufSize)
        pitchWrite.initialize(repeating: 0, count: Self.maxChannels)
        pitchPhase.initialize(repeating: 0, count: Self.maxChannels)
        reverbBuf.initialize(repeating: 0, count: Self.reverbBufSize)
        reverbIdx.initialize(repeating: 0, count: Self.maxChannels * 6)
        reverbFilt.initialize(repeating: 0, count: Self.maxChannels * 4)
        var slot = 0
        while slot < 3 {
            Self.fillIdentity(sets + slot * Self.setSize, rate: 48000, epoch: 0)
            slot += 1
        }
        current.initialize(from: sets, count: Self.setSize)
    }

    func deallocate() {
        sets.deallocate()
        exchange.deallocate()
        writer.deallocate()
        reader.deallocate()
        current.deallocate()
        history.deallocate()
        writerFormat.deallocate()
        limiterEnv.deallocate()
        pitchBuf.deallocate()
        pitchWrite.deallocate()
        pitchPhase.deallocate()
        reverbBuf.deallocate()
        reverbIdx.deallocate()
        reverbFilt.deallocate()
    }

    // MARK: - Писатель: главный поток

    /// Первый набор: до запуска звука, поэтому сразу без перехода.
    func start(bands: UnsafeBufferPointer<Double>, rate: Double,
               limiterEnabled: Bool = false, limiterThreshold: Double = -1, limiterRelease: Double = 100,
               pitch: Double = 0, reverbMix: Double = 0, reverbRoom: Double = 50) {
        publish(bands: bands, rate: rate,
                limiterEnabled: limiterEnabled, limiterThreshold: limiterThreshold, limiterRelease: limiterRelease,
                pitch: pitch, reverbMix: reverbMix, reverbRoom: reverbRoom)
        _ = begin(channels: 0)
        current.update(from: target, count: Self.setSize)
        reader[2] = 0
    }

    /// Посчитать новый набор и отдать читателю. Другая частота значит новый номер формата: читатель обнулит историю.
    func publish(bands: UnsafeBufferPointer<Double>, rate: Double,
                 limiterEnabled: Bool = false, limiterThreshold: Double = -1, limiterRelease: Double = 100,
                 pitch: Double = 0, reverbMix: Double = 0, reverbRoom: Double = 50) {
        let usable = rate.isFinite && rate > 0 ? rate : 48000
        if writerFormat[0] != usable {
            writerFormat[0] = usable
            writerFormat[1] += 1
        }
        let set = sets + Int(writer.pointee) * Self.setSize
        Self.fill(set, bands: bands, rate: usable, epoch: writerFormat[1],
                  limiterEnabled: limiterEnabled, limiterThreshold: limiterThreshold, limiterRelease: limiterRelease,
                  pitch: pitch, reverbMix: reverbMix, reverbRoom: reverbRoom)
        // Замена с барьером: набор виден читателю только целиком. Спорит с нею один читатель, поэтому цикл короткий.
        var old = exchange.pointee
        while !OSAtomicCompareAndSwap32Barrier(old, writer.pointee | Self.freshBit, exchange) { old = exchange.pointee }
        writer.pointee = old & ~Self.freshBit
    }

    /// Набор по значениям полос и эффектов, без публикации.
    static func fill(_ set: UnsafeMutablePointer<Double>, bands: UnsafeBufferPointer<Double>, rate: Double, epoch: Double,
                     limiterEnabled: Bool = false, limiterThreshold: Double = -1, limiterRelease: Double = 100,
                     pitch: Double = 0, reverbMix: Double = 0, reverbRoom: Double = 50) {
        fillIdentity(set, rate: rate, epoch: epoch)
        var eqActive = false
        var band = 0
        while band < Self.bands {
            // Сюда значения приходят проверенными; зажим и нули на случай ошибки выше.
            let raw = band < bands.count ? bands[band] : 0
            let gain = raw.isFinite ? (raw > 12 ? 12 : (raw < -12 ? -12 : raw)) : 0
            if gain != 0 { eqActive = true }
            // И на 0 дБ настоящие коэффициенты, а не единичные: у полки полюса почти на единице, и переход от них к единичному
            // набору был бы почти скачком уже на первых кадрах. Рядом стоящие наборы идут друг к другу ровно.
            biquad(set + band * stageSize, band: band, gain: gain, rate: rate)
            band += 1
        }
        let clampedThreshDB = limiterThreshold.isFinite ? (limiterThreshold > 0 ? 0 : (limiterThreshold < -12 ? -12 : limiterThreshold)) : -1
        let clampedReleaseMs = limiterRelease.isFinite ? (limiterRelease > 500 ? 500 : (limiterRelease < 20 ? 20 : limiterRelease)) : 100
        let clampedPitch = pitch.isFinite ? (pitch > 12 ? 12 : (pitch < -12 ? -12 : pitch)) : 0
        let clampedReverbMix = reverbMix.isFinite ? (reverbMix > 100 ? 100 : (reverbMix < 0 ? 0 : reverbMix)) : 0
        let clampedReverbRoom = reverbRoom.isFinite ? (reverbRoom > 100 ? 100 : (reverbRoom < 0 ? 0 : reverbRoom)) : 50

        let fxActive = limiterEnabled || clampedPitch != 0 || clampedReverbMix > 0
        let active = eqActive || fxActive
        set[preamp] = active ? 1 / peakResponse(set, rate: rate) : 1
        set[limiterShare] = active ? 1 : 0
        set[manualLimiterMix] = limiterEnabled ? 1 : 0
        set[manualLimiterThreshold] = limiterEnabled ? pow(10, clampedThreshDB / 20) : 1
        set[manualLimiterRelease] = exp(-1 / (rate * (clampedReleaseMs / 1000)))
        set[pitchRatio] = clampedPitch != 0 ? pow(2, clampedPitch / 12) : 1
        set[pitchMix] = clampedPitch != 0 ? 1 : 0
        set[Self.reverbMix] = (clampedReverbMix / 100) * 0.65
        set[reverbFeedback] = 0.55 + 0.37 * (clampedReverbRoom / 100)
        set[reverbDamp] = 0.25
    }

    /// Наибольшее усиление всей цепочки по сетке частот, не меньше 1. Соседние полосы через октаву складываются: все +12 дают около
    /// +19 дБ, и предусиление по одной полосе оставляло бы работу ограничителю на обычной музыке. Остаток между точками ловит он.
    private static func peakResponse(_ set: UnsafeMutablePointer<Double>, rate: Double) -> Double {
        var peak = 1.0
        var point = 0
        while point < 64 {
            let frequency = 20 * pow(1000, Double(point) / 63)
            point += 1
            guard frequency < rate * 0.49 else { break }
            let w = 2 * Double.pi * frequency / rate
            let c1 = cos(w), c2 = cos(2 * w), s1 = sin(w), s2 = sin(2 * w)
            var power = 1.0
            var band = 0
            while band < bands {
                let c = set + band * stageSize
                let topRe = c[0] + c[1] * c1 + c[2] * c2, topIm = c[1] * s1 + c[2] * s2
                let lowRe = 1 + c[3] * c1 + c[4] * c2, lowIm = c[3] * s1 + c[4] * s2
                power *= (topRe * topRe + topIm * topIm) / (lowRe * lowRe + lowIm * lowIm)
                band += 1
            }
            let size = power.squareRoot()
            if size > peak { peak = size }
        }
        return peak
    }

    private static func fillIdentity(_ set: UnsafeMutablePointer<Double>, rate: Double, epoch: Double) {
        var i = 0
        while i < setSize {
            set[i] = 0
            i += 1
        }
        var band = 0
        while band < bands {
            set[band * stageSize] = 1
            band += 1
        }
        set[preamp] = 1
        set[manualLimiterThreshold] = 1
        set[manualLimiterRelease] = exp(-1 / (rate * 0.1))
        set[pitchRatio] = 1
        set[reverbFeedback] = 0.735
        set[reverbDamp] = 0.25
        set[smoothStep] = 1 - exp(-1 / (rate * 0.005))
        set[formatEpoch] = epoch
    }

    /// Частота расчёта полосы: 32 Гц ... 16 кГц через октаву. У полок угол внутри диапазона: при угле на подписи там вышла бы половина подъёма.
    private static func corner(_ band: Int) -> Double {
        switch band {
        case 0: return 60
        case 1: return 64
        case 2: return 125
        case 3: return 250
        case 4: return 500
        case 5: return 1000
        case 6: return 2000
        case 7: return 4000
        case 8: return 8000
        default: return 9000
        }
    }

    /// Коэффициенты одной полосы. Полоса выше почти-Найквиста остаётся единичной: при низкой частоте устройства (Bluetooth-гарнитура)
    /// формула не имеет смысла, а 16 кГц при 44,1 кГц ещё считается: угол полки 9 кГц.
    private static func biquad(_ out: UnsafeMutablePointer<Double>, band: Int, gain: Double, rate: Double) {
        let frequency = corner(band)
        guard frequency < rate * 0.45 else { return }
        let a = pow(10, gain / 40)
        let w = 2 * Double.pi * frequency / rate
        let cosW = cos(w)
        let sinW = sin(w)
        var b0, b1, b2, a0, a1, a2: Double
        if band == 0 || band == bands - 1 {
            // Наклон S = 1.
            let root = 2 * a.squareRoot() * sinW / 2.0.squareRoot()
            if band == 0 {
                b0 = a * ((a + 1) - (a - 1) * cosW + root)
                b1 = 2 * a * ((a - 1) - (a + 1) * cosW)
                b2 = a * ((a + 1) - (a - 1) * cosW - root)
                a0 = (a + 1) + (a - 1) * cosW + root
                a1 = -2 * ((a - 1) + (a + 1) * cosW)
                a2 = (a + 1) + (a - 1) * cosW - root
            } else {
                b0 = a * ((a + 1) + (a - 1) * cosW + root)
                b1 = -2 * a * ((a - 1) + (a + 1) * cosW)
                b2 = a * ((a + 1) + (a - 1) * cosW - root)
                a0 = (a + 1) - (a - 1) * cosW + root
                a1 = 2 * ((a - 1) - (a + 1) * cosW)
                a2 = (a + 1) - (a - 1) * cosW - root
            }
        } else {
            // Q = 1,41, полоса в октаву: соседняя задета примерно на 21 % подъёма, следующая на 4 %.
            let alpha = sinW / (2 * 1.41)
            b0 = 1 + alpha * a
            b1 = -2 * cosW
            b2 = 1 - alpha * a
            a0 = 1 + alpha / a
            a1 = -2 * cosW
            a2 = 1 - alpha / a
        }
        out[0] = b0 / a0
        out[1] = b1 / a0
        out[2] = b2 / a0
        out[3] = a1 / a0
        out[4] = a2 / a0
    }

    // MARK: - Реалтайм: никаких аллокаций, блокировок и логов. Страж: Tests/run-mixer-eq-check.sh

    /// Предусиление текущего набора.
    var currentPreamp: Double { current[Self.preamp] }

    /// Набор, к которому идёт звук. Принадлежит читателю.
    var target: UnsafeMutablePointer<Double> { sets + reader[0] * Self.setSize }

    /// Забрать свежий набор, если он есть: писатель положит следующий уже в другой.
    func takeLatest() {
        var word = exchange.pointee
        while word & Self.freshBit != 0 {
            if OSAtomicCompareAndSwap32Barrier(word, Int32(reader[0]), exchange) {
                reader[0] = Int(word & ~Self.freshBit)
                reader[2] = 1
                return
            }
            word = exchange.pointee
        }
    }

    /// Начало буфера: свежий набор и смена формата. true — эквалайзер работает, false — путь звука прежний.
    func begin(channels: Int) -> Bool {
        takeLatest()
        let set = target
        if set[Self.formatEpoch] != current[Self.formatEpoch] {
            // Другая частота: старая история к новым коэффициентам не подходит, и плавно идти не от чего.
            current.update(from: set, count: Self.setSize)
            clearHistory()
            reader[2] = 0
        }
        if channels != reader[1] {
            reader[1] = channels
            clearHistory()
        }
        return reader[2] != 0 || set[Self.limiterShare] != 0
    }

    /// Один шаг сглаживания на кадр.
    @inline(__always) func advance() {
        guard reader[2] != 0 else { return }
        let set = target
        let step = set[Self.smoothStep]
        var i = 0
        while i < Self.smoothed {
            current[i] += (set[i] - current[i]) * step
            i += 1
        }
    }

    /// Один отсчёт канала: предусиление, полосы, ограничитель. Выход всегда в [−1; 1].
    @inline(__always) func process(_ sample: Float, channel: Int) -> Float {
        var x = Double(sample) * current[Self.preamp]
        let memory = history + channel * Self.historyPerChannel
        var band = 0
        while band < Self.bands {
            let c = current + band * Self.stageSize
            let s = memory + band * 4
            var y = c[0] * x + c[1] * s[0] + c[2] * s[1] - c[3] * s[2] - c[4] * s[3]
            if y > -Self.silence && y < Self.silence { y = 0 }
            s[1] = s[0]
            s[0] = x
            s[3] = s[2]
            s[2] = y
            x = y
            band += 1
        }
        // NaN, бесконечность и огромные значения со входа прошли все полосы и лежат в истории: стираем, на выходе тишина.
        if !(x > -1e6 && x < 1e6) {
            memset(memory, 0, Self.historyPerChannel * MemoryLayout<Double>.size)
            limiterEnv[channel] = 1
            return 0
        }
        // Сдвиг высоты тона (двухголовая линия задержки с гладким окном).
        let pMix = current[Self.pitchMix]
        if pMix > 1e-5 {
            let pBuf = pitchBuf + channel * Self.pitchBufSize
            let wIdx = pitchWrite[channel]
            pBuf[wIdx] = x
            pitchWrite[channel] = (wIdx + 1) & Self.pitchBufMask
            let window = Double(Self.pitchWindow)
            var ph = pitchPhase[channel] + (1.0 - current[Self.pitchRatio]) / window
            if ph >= 1.0 { ph -= 1.0 } else if ph < 0.0 { ph += 1.0 }
            pitchPhase[channel] = ph
            let ph2 = ph >= 0.5 ? ph - 0.5 : ph + 0.5
            let p1 = Double(wIdx) - (ph * window + 1.0)
            let i1 = Int(floor(p1))
            let f1 = p1 - Double(i1)
            let s1 = pBuf[i1 & Self.pitchBufMask] * (1.0 - f1) + pBuf[(i1 + 1) & Self.pitchBufMask] * f1
            let p2 = Double(wIdx) - (ph2 * window + 1.0)
            let i2 = Int(floor(p2))
            let f2 = p2 - Double(i2)
            let s2 = pBuf[i2 & Self.pitchBufMask] * (1.0 - f2) + pBuf[(i2 + 1) & Self.pitchBufMask] * f2
            let t1 = ph < 0.5 ? ph * 2.0 : (1.0 - ph) * 2.0
            let w1 = t1 * t1 * (3.0 - 2.0 * t1)
            let pitched = s1 * w1 + s2 * (1.0 - w1)
            x = x + (pitched - x) * pMix
        }
        // Реверберация: 4 параллельных гребенчатых фильтра с демпфированием и 2 всепропускающих.
        let rMix = current[Self.reverbMix]
        if rMix > 1e-5 {
            let rBase = reverbBuf + channel * Self.reverbPerChannel
            let rIdx = reverbIdx + channel * 6
            let rFilt = reverbFilt + channel * 4
            let fb = current[Self.reverbFeedback]
            let damp = current[Self.reverbDamp]
            let invDamp = 1.0 - damp
            let odd = channel & 1
            var offset = 0
            var wet = 0.0
            var comb = 0
            while comb < 4 {
                let len = Self.reverbDelay(comb, odd: odd)
                let buf = rBase + offset
                var idx = rIdx[comb]
                let out = buf[idx]
                var filt = out * invDamp + rFilt[comb] * damp
                if filt > -Self.silence && filt < Self.silence { filt = 0 }
                rFilt[comb] = filt
                var nextVal = x * 0.25 + filt * fb
                if nextVal > -Self.silence && nextVal < Self.silence { nextVal = 0 }
                buf[idx] = nextVal
                idx += 1
                if idx >= len { idx = 0 }
                rIdx[comb] = idx
                wet += out
                offset += len
                comb += 1
            }
            var ap = 0
            while ap < 2 {
                let len = Self.reverbDelay(4 + ap, odd: odd)
                let buf = rBase + offset
                var idx = rIdx[4 + ap]
                let delayed = buf[idx]
                var nextVal = wet + delayed * 0.5
                if nextVal > -Self.silence && nextVal < Self.silence { nextVal = 0 }
                buf[idx] = nextVal
                idx += 1
                if idx >= len { idx = 0 }
                rIdx[4 + ap] = idx
                wet = delayed - wet * 0.5
                offset += len
                ap += 1
            }
            x = x * (1.0 - rMix * 0.35) + wet * rMix
        }
        // Ручной лимитер с плавной атакой и отпусканием.
        let limMix = current[Self.manualLimiterMix]
        if limMix > 1e-5 {
            let thresh = current[Self.manualLimiterThreshold]
            let absX = x < 0 ? -x : x
            let targetGain = absX > thresh ? thresh / absX : 1.0
            var env = limiterEnv[channel]
            if targetGain < env {
                env += (targetGain - env) * 0.25
            } else {
                env = targetGain + (env - targetGain) * current[Self.manualLimiterRelease]
            }
            limiterEnv[channel] = env
            x = x + (x * env - x) * limMix
        }
        if !(x > -1e6 && x < 1e6) {
            clearChannelEffects(channel)
            return 0
        }
        let limited = Self.softLimit(x)
        var out = x + (limited - x) * current[Self.limiterShare]
        if out > 1 { out = 1 } else if out < -1 { out = -1 }
        return Float(out)
    }

    /// Конец буфера: переход дошёл до цели — фиксируем её, ровная цель отключает эквалайзер до следующей смены.
    func end() {
        guard reader[2] != 0 else { return }
        let set = target
        var i = 0
        while i < Self.smoothed {
            let gap = set[i] - current[i]
            if gap > Self.settled || gap < -Self.settled { return }
            i += 1
        }
        current.update(from: set, count: Self.setSize)
        reader[2] = 0
        if set[Self.limiterShare] == 0 { clearHistory() }
    }

    @inline(__always) private static func reverbDelay(_ stage: Int, odd: Int) -> Int {
        switch stage {
        case 0: return odd == 0 ? 1557 : 1583
        case 1: return odd == 0 ? 1617 : 1637
        case 2: return odd == 0 ? 1491 : 1511
        case 3: return odd == 0 ? 1422 : 1447
        case 4: return odd == 0 ? 225 : 241
        default: return odd == 0 ? 556 : 571
        }
    }

    private func clearChannelEffects(_ channel: Int) {
        limiterEnv[channel] = 1
        memset(pitchBuf + channel * Self.pitchBufSize, 0, Self.pitchBufSize * MemoryLayout<Double>.size)
        pitchWrite[channel] = 0
        pitchPhase[channel] = 0
        memset(reverbBuf + channel * Self.reverbPerChannel, 0, Self.reverbPerChannel * MemoryLayout<Double>.size)
        memset(reverbIdx + channel * 6, 0, 6 * MemoryLayout<Int>.size)
        memset(reverbFilt + channel * 4, 0, 4 * MemoryLayout<Double>.size)
    }

    private func clearHistory() {
        memset(history, 0, Self.historySize * MemoryLayout<Double>.size)
        var c = 0
        while c < Self.maxChannels {
            limiterEnv[c] = 1
            c += 1
        }
        memset(pitchBuf, 0, Self.maxChannels * Self.pitchBufSize * MemoryLayout<Double>.size)
        memset(pitchWrite, 0, Self.maxChannels * MemoryLayout<Int>.size)
        memset(pitchPhase, 0, Self.maxChannels * MemoryLayout<Double>.size)
        memset(reverbBuf, 0, Self.reverbBufSize * MemoryLayout<Double>.size)
        memset(reverbIdx, 0, Self.maxChannels * 6 * MemoryLayout<Int>.size)
        memset(reverbFilt, 0, Self.maxChannels * 4 * MemoryLayout<Double>.size)
    }

    /// Ниже порога без изменений, выше плавно к единице: наклон на пороге 1, щелчка нет.
    @inline(__always) static func softLimit(_ x: Double) -> Double {
        let size = x < 0 ? -x : x
        guard size > limiterKnee else { return x }
        let over = (size - limiterKnee) / (1 - limiterKnee)
        let limited = limiterKnee + (1 - limiterKnee) * over / (1 + over)
        return x < 0 ? -limited : limited
    }
}
