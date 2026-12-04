package main

import (
	"fmt"
	"os"

	webview "github.com/jchv/go-webview2"
)

func main() {
	w := webview.NewWithOptions(webview.WebViewOptions{
		AutoFocus: true,
		Debug:     true,
		DataPath:  os.Getenv("WV2_DATA"),
		WindowOptions: webview.WindowOptions{
			Title:  "HL-TEST",
			Width:  420,
			Height: 620,
			Center: true,
		},
	})
	if w == nil {
		fmt.Println("webview 创建失败")
		return
	}
	defer w.Destroy()
	url := os.Getenv("WV2_TEST_URL")
	if url == "" {
		url = "http://127.0.0.1:8080/"
	}
	w.Navigate(url)
	w.Run()
}
