#Requires AutoHotkey v2.0
#SingleInstance Force
Persistent

; Folder where shared CSV files live on the Host PC
DataDir := A_ScriptDir "\POS_Data"
if !DirExist(DataDir)
    DirCreate(DataDir)

HistoryFile := DataDir "\register-transactions.csv"
CustomersFile := DataDir "\register-customers.csv"
ReceiptSettingsFile := DataDir "\receipt-settings.json"
HistoryHeader := "Date,Customer Name,Phone,Email,Address,City,State,Zip Code,Items,Subtotal,Discount,Tax,Total,Tendered,Change,Tender Type,Check Number"

try EnsureHistoryHeader()

; Global Hotkey: Press Ctrl+Alt+D anytime to pop the drawer directly
^!d:: {
    try KickDrawer("192.168.2.140", 9100, 0, 25, 250)
    catch as e
        TrayTip("Drawer Error", e.Message, 3)
}

; Initialize Winsock
wsaData := Buffer(408, 0)
if DllCall("ws2_32\WSAStartup", "UShort", 0x0202, "Ptr", wsaData) != 0 {
    MsgBox("WSAStartup failed")
    ExitApp()
}

; Bind to 0.0.0.0:9191 so other registers on your LAN can reach it
listenSock := DllCall("ws2_32\socket", "Int", 2, "Int", 1, "Int", 6, "Ptr")
sockAddr := Buffer(16, 0)
NumPut("UShort", 2, sockAddr, 0)
NumPut("UShort", DllCall("ws2_32\htons", "UShort", 9191, "UShort"), sockAddr, 2)
NumPut("UInt", DllCall("ws2_32\inet_addr", "AStr", "0.0.0.0", "UInt"), sockAddr, 4)

if DllCall("ws2_32\bind", "Ptr", listenSock, "Ptr", sockAddr, "Int", 16) != 0 {
    MsgBox("Port 9191 is already in use.")
    ExitApp()
}
DllCall("ws2_32\listen", "Ptr", listenSock, "Int", 5)

nonBlock := Buffer(4, 0)
NumPut("UInt", 1, nonBlock, 0)
DllCall("ws2_32\ioctlsocket", "Ptr", listenSock, "UInt", 0x8004667E, "Ptr", nonBlock)

SetTimer(CheckConnections, 15)

CheckConnections() {
    global listenSock
    clientSock := DllCall("ws2_32\accept", "Ptr", listenSock, "Ptr", 0, "Ptr", 0, "Ptr")
    if (clientSock = -1 || clientSock = 0xFFFFFFFFFFFFFFFF)
        return

    ; Switch client socket to blocking with a 5-second timeout
    blk := Buffer(4, 0)
    DllCall("ws2_32\ioctlsocket", "Ptr", clientSock, "UInt", 0x8004667E, "Ptr", blk)
    timeout := Buffer(4, 0)
    NumPut("UInt", 5000, timeout, 0)
    DllCall("ws2_32\setsockopt", "Ptr", clientSock, "Int", 0xFFFF, "Int", 0x1006, "Ptr", timeout, "Int", 4)

    reqText := ReadFullHttpRequest(clientSock)
    if (reqText != "")
        HandleHttpRequest(clientSock, reqText)

    DllCall("ws2_32\closesocket", "Ptr", clientSock)
}

; Reads headers and loops until full Content-Length body arrives (prevents truncation on large CSVs / print payloads)
ReadFullHttpRequest(sock) {
    raw := ""
    buf := Buffer(32768, 0)
    headerEnd := 0
    contentLen := 0

    loop {
        bytes := DllCall("ws2_32\recv", "Ptr", sock, "Ptr", buf, "Int", 32767, "Int", 0)
        if (bytes <= 0)
            break
        raw .= StrGet(buf, bytes, "UTF-8")

        if (headerEnd = 0) {
            pos := InStr(raw, "`r`n`r`n")
            if (pos > 0) {
                headerEnd := pos + 3
                headers := SubStr(raw, 1, pos)
                if RegExMatch(headers, "i)Content-Length:\s*(\d+)", &m)
                    contentLen := Integer(m[1])
            }
        }
        if (headerEnd > 0) {
            bodyBytes := StrPut(SubStr(raw, headerEnd + 1), "UTF-8") - 1
            if (bodyBytes >= contentLen)
                break
        }
    }
    return raw
}

HandleHttpRequest(sock, reqText) {
    global HistoryFile, CustomersFile, ReceiptSettingsFile, HistoryHeader
    firstLine := StrSplit(reqText, "`r`n")[1]
    parts := StrSplit(firstLine, " ")
    method := parts.Length >= 1 ? parts[1] : ""
    path := parts.Length >= 2 ? parts[2] : ""

    cors := "Access-Control-Allow-Origin: *`r`n"
          . "Access-Control-Allow-Methods: POST, GET, OPTIONS`r`n"
          . "Access-Control-Allow-Headers: Content-Type`r`n"
          . "Access-Control-Allow-Private-Network: true`r`n"

    if (method = "OPTIONS") {
        SendHttpResponse(sock, "204 No Content", cors, "")
        return
    }

    bodyPos := InStr(reqText, "`r`n`r`n")
    body := bodyPos > 0 ? SubStr(reqText, bodyPos + 4) : ""

    if (path = "/status") {
        SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        return
    }

    ; --- SHARED CSV ENDPOINTS ---
    if (path = "/csv/history" && method = "GET") {
        try EnsureHistoryHeader()
        content := FileExist(HistoryFile) ? FileRead(HistoryFile, "UTF-8") : ""
        SendHttpResponse(sock, "200 OK", cors . "Content-Type: text/csv; charset=utf-8`r`n", content)
        return
    }

    if (path = "/csv/history/append" && method = "POST") {
        try {
            if !FileExist(HistoryFile)
                FileAppend(HistoryHeader "`n", HistoryFile, "UTF-8-RAW")
            else
                EnsureHistoryHeader()
            FileAppend(body, HistoryFile, "UTF-8-RAW")
            SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        } catch as err {
            SendHttpResponse(sock, "500 Internal Server Error", cors . "Content-Type: application/json`r`n", '{"ok":false,"error":"File locked"}')
        }
        return
    }

    if (path = "/csv/customers" && method = "GET") {
        content := FileExist(CustomersFile) ? FileRead(CustomersFile, "UTF-8") : ""
        SendHttpResponse(sock, "200 OK", cors . "Content-Type: text/csv; charset=utf-8`r`n", content)
        return
    }

    if (path = "/csv/customers" && method = "POST") {
        try {
            f := FileOpen(CustomersFile, "w", "UTF-8-RAW")
            f.Write(body)
            f.Close()
            SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        } catch as err {
            SendHttpResponse(sock, "500 Internal Server Error", cors . "Content-Type: application/json`r`n", '{"ok":false,"error":"File locked"}')
        }
        return
    }

    ; --- OPTIONAL RECEIPT SETTINGS SYNC ---
    if (path = "/settings/receipt" && method = "GET") {
        content := FileExist(ReceiptSettingsFile) ? FileRead(ReceiptSettingsFile, "UTF-8") : "{}"
        if (Trim(content) = "")
            content := "{}"
        SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json; charset=utf-8`r`n", content)
        return
    }

    if (path = "/settings/receipt" && method = "POST") {
        try {
            f := FileOpen(ReceiptSettingsFile, "w", "UTF-8-RAW")
            f.Write(body)
            f.Close()
            SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        } catch as err {
            SendHttpResponse(sock, "500 Internal Server Error", cors . "Content-Type: application/json`r`n", '{"ok":false,"error":"Could not write receipt settings"}')
        }
        return
    }

    ; --- CASH DRAWER KICK ---
    if (path = "/kick") {
        ip := "192.168.2.140", port := 9100, pin := 0, t1 := 25, t2 := 250
        if RegExMatch(body, '"ip"\s*:\s*"([^"]+)"', &m)
            ip := m[1]
        if RegExMatch(body, '"port"\s*:\s*(\d+)', &m)
            port := Integer(m[1])
        if RegExMatch(body, '"pin"\s*:\s*(\d+)', &m)
            pin := Integer(m[1])
        if RegExMatch(body, '"t1"\s*:\s*(\d+)', &m)
            t1 := Integer(m[1])
        if RegExMatch(body, '"t2"\s*:\s*(\d+)', &m)
            t2 := Integer(m[1])

        try {
            KickDrawer(ip, port, pin, t1, t2)
            SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        } catch as err {
            errJson := '{"ok":false,"error":"' StrReplace(err.Message, '"', '\"') '"}'
            SendHttpResponse(sock, "500 Internal Server Error", cors . "Content-Type: application/json`r`n", errJson)
        }
        return
    }

    ; --- RAW ESC/POS PRINT ---
    if (path = "/print" && method = "POST") {
        ip := "192.168.2.140", port := 9100, dataBase64 := ""
        if RegExMatch(body, '"ip"\s*:\s*"([^"]+)"', &m)
            ip := m[1]
        if RegExMatch(body, '"port"\s*:\s*(\d+)', &m)
            port := Integer(m[1])
        if RegExMatch(body, '"dataBase64"\s*:\s*"([A-Za-z0-9+/=]+)"', &m)
            dataBase64 := m[1]

        if (dataBase64 = "") {
            SendHttpResponse(sock, "400 Bad Request", cors . "Content-Type: application/json`r`n", '{"ok":false,"error":"Missing dataBase64"}')
            return
        }

        try {
            SendTcpBase64(ip, port, dataBase64)
            SendHttpResponse(sock, "200 OK", cors . "Content-Type: application/json`r`n", '{"ok":true}')
        } catch as err {
            errJson := '{"ok":false,"error":"' StrReplace(err.Message, '"', '\"') '"}'
            SendHttpResponse(sock, "500 Internal Server Error", cors . "Content-Type: application/json`r`n", errJson)
        }
        return
    }

    SendHttpResponse(sock, "404 Not Found", cors, "")
}

SendHttpResponse(sock, status, headers, body) {
    bodyBytes := StrPut(body, "UTF-8") - 1
    resp := "HTTP/1.1 " status "`r`n"
          . headers
          . "Content-Length: " bodyBytes "`r`n"
          . "Connection: close`r`n`r`n"
          . body
    outBuf := Buffer(StrPut(resp, "UTF-8"), 0)
    len := StrPut(resp, outBuf, "UTF-8") - 1
    DllCall("ws2_32\send", "Ptr", sock, "Ptr", outBuf, "Int", len, "Int", 0)
}

SendTcpRaw(ip, port, dataBuf, dataLen) {
    s := DllCall("ws2_32\socket", "Int", 2, "Int", 1, "Int", 6, "Ptr")
    if (s = -1 || s = 0xFFFFFFFFFFFFFFFF)
        throw Error("Failed to create socket")

    timeout := Buffer(4, 0)
    NumPut("UInt", 5000, timeout, 0)
    DllCall("ws2_32\setsockopt", "Ptr", s, "Int", 0xFFFF, "Int", 0x1005, "Ptr", timeout, "Int", 4)

    addr := Buffer(16, 0)
    NumPut("UShort", 2, addr, 0)
    NumPut("UShort", DllCall("ws2_32\htons", "UShort", port, "UShort"), addr, 2)
    NumPut("UInt", DllCall("ws2_32\inet_addr", "AStr", ip, "UInt"), addr, 4)

    if DllCall("ws2_32\connect", "Ptr", s, "Ptr", addr, "Int", 16) != 0 {
        DllCall("ws2_32\closesocket", "Ptr", s)
        throw Error("Could not connect to " ip ":" port)
    }

    sentTotal := 0
    while (sentTotal < dataLen) {
        chunk := DllCall("ws2_32\send", "Ptr", s, "Ptr", dataBuf.Ptr + sentTotal, "Int", dataLen - sentTotal, "Int", 0)
        if (chunk <= 0) {
            DllCall("ws2_32\closesocket", "Ptr", s)
            throw Error("TCP send failed to " ip ":" port)
        }
        sentTotal += chunk
    }
    DllCall("ws2_32\closesocket", "Ptr", s)
}

SendTcpBase64(ip, port, b64) {
    outLen := 0
    if !DllCall("crypt32\CryptStringToBinaryW", "WStr", b64, "UInt", 0, "UInt", 1, "Ptr", 0, "UInt*", &outLen, "Ptr", 0, "Ptr", 0)
        throw Error("Invalid Base64 print payload")
    if (outLen <= 0)
        throw Error("Empty print payload")
    outBuf := Buffer(outLen, 0)
    if !DllCall("crypt32\CryptStringToBinaryW", "WStr", b64, "UInt", 0, "UInt", 1, "Ptr", outBuf, "UInt*", &outLen, "Ptr", 0, "Ptr", 0)
        throw Error("Failed to decode Base64 print payload")
    SendTcpRaw(ip, port, outBuf, outLen)
}

KickDrawer(ip, port, pin, t1, t2) {
    cmd := Buffer(5, 0)
    NumPut("UChar", 0x1B, "UChar", 0x70, "UChar", pin, "UChar", t1, "UChar", t2, cmd, 0)
    SendTcpRaw(ip, port, cmd, 5)
}

EnsureHistoryHeader() {
    global HistoryFile, HistoryHeader
    if !FileExist(HistoryFile)
        return
    txt := FileRead(HistoryFile, "UTF-8")
    if (txt = "") {
        f := FileOpen(HistoryFile, "w", "UTF-8-RAW")
        f.Write(HistoryHeader "`n")
        f.Close()
        return
    }
    nlPos := InStr(txt, "`n")
    firstLine := nlPos > 0 ? RTrim(SubStr(txt, 1, nlPos - 1), "`r") : RTrim(txt, "`r")
    if (firstLine != HistoryHeader && InStr(firstLine, "Date,Customer Name,Phone,Email,Address,Items,") = 1) {
        rest := nlPos > 0 ? SubStr(txt, nlPos + 1) : ""
        f := FileOpen(HistoryFile, "w", "UTF-8-RAW")
        f.Write(HistoryHeader "`n" rest)
        f.Close()
    }
}

