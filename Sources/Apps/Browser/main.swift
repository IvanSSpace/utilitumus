// Точка входа утилиты «Браузер».
MainActor.assumeIsolated {
    // И при выключенной утилите ссылки идут через помощника к основному браузеру.
    BrowserLinkHandler.live.prepareNewestInstalled()
    SatelliteMain.run(BrowserModule())
}
