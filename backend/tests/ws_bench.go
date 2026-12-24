// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net/url"
	"sync"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

// WebSocketMessage 消息结构
type WebSocketMessage struct {
	Type       string `json:"type"`
	ToUserID   int64  `json:"to_user_id,omitempty"`
	FromUserID int64  `json:"from_user_id,omitempty"`
	Ciphertext string `json:"ciphertext,omitempty"`
	MessageKey string `json:"message_key,omitempty"`
	Timestamp  int64  `json:"timestamp"`
	Status     string `json:"status,omitempty"`
	Error      string `json:"error,omitempty"`
}

// TestConfig 测试配置
type TestConfig struct {
	URL         string        // WebSocket 服务器 URL
	Connections int           // 并发连接数
	Duration    time.Duration // 测试持续时间
	MessageRate int           // 每秒发送消息数（每个连接）
	Token       string        // JWT Token
}

// Stats 统计信息
type Stats struct {
	TotalConnections   int64
	SuccessConnections int64
	FailedConnections  int64
	MessagesSent       int64
	MessagesReceived   int64
	TotalLatency       int64
	MinLatency         int64
	MaxLatency         int64
	Errors             int64
}

var stats Stats

func main() {
	// 解析命令行参数
	var config TestConfig
	flag.StringVar(&config.URL, "url", "ws://localhost:8080/api/v1/ws/connect", "WebSocket 服务器 URL")
	flag.IntVar(&config.Connections, "c", 1000, "并发连接数")
	flag.DurationVar(&config.Duration, "d", 60*time.Second, "测试持续时间")
	flag.IntVar(&config.MessageRate, "r", 10, "每秒消息数（每个连接）")
	flag.StringVar(&config.Token, "token", "", "JWT Token（如果需要）")
	flag.Parse()

	log.Printf("===========================================")
	log.Printf("WebSocket 并发压力测试")
	log.Printf("===========================================")
	log.Printf("服务器地址: %s", config.URL)
	log.Printf("并发连接数: %d", config.Connections)
	log.Printf("测试时长: %v", config.Duration)
	log.Printf("消息速率: %d msg/s (每连接)", config.MessageRate)
	log.Printf("总消息数: %d msg/s (预期)", config.Connections*config.MessageRate)
	log.Printf("===========================================\n")

	// 准备测试
	var wg sync.WaitGroup
	startTime := time.Now()

	// 启动统计协程
	go printStats(startTime, config.Duration)

	// 创建连接池
	log.Printf("[启动] 正在创建 %d 个 WebSocket 连接...", config.Connections)

	batchSize := 100 // 每批创建 100 个连接
	for i := 0; i < config.Connections; i += batchSize {
		end := i + batchSize
		if end > config.Connections {
			end = config.Connections
		}

		for j := i; j < end; j++ {
			wg.Add(1)
			go testClient(j+1, &config, &wg, startTime)
		}

		// 每批之间等待一下，避免过快
		time.Sleep(100 * time.Millisecond)
	}

	// 等待所有连接完成
	wg.Wait()

	// 输出最终统计
	printFinalStats(time.Since(startTime))
}

// testClient 测试单个客户端
func testClient(clientID int, config *TestConfig, wg *sync.WaitGroup, startTime time.Time) {
	defer wg.Done()

	// 构建 URL
	u, err := url.Parse(config.URL)
	if err != nil {
		atomic.AddInt64(&stats.FailedConnections, 1)
		atomic.AddInt64(&stats.Errors, 1)
		return
	}

	// 添加 token（如果没有提供，使用 clientID 作为模拟）
	token := config.Token
	if token == "" {
		// 如果没有 token，则不进行认证测试（会失败）
		atomic.AddInt64(&stats.FailedConnections, 1)
		atomic.AddInt64(&stats.Errors, 1)
		return
	}

	q := u.Query()
	q.Set("token", token)
	u.RawQuery = q.Encode()

	// 连接
	conn, _, err := websocket.DefaultDialer.Dial(u.String(), nil)
	if err != nil {
		atomic.AddInt64(&stats.FailedConnections, 1)
		atomic.AddInt64(&stats.Errors, 1)
		return
	}
	defer conn.Close()

	atomic.AddInt64(&stats.TotalConnections, 1)
	atomic.AddInt64(&stats.SuccessConnections, 1)

	// 启动读协程
	done := make(chan struct{})
	go readMessages(conn, done)

	// 发送消息
	ticker := time.NewTicker(time.Second / time.Duration(config.MessageRate))
	defer ticker.Stop()

	endTime := startTime.Add(config.Duration)

	for time.Now().Before(endTime) {
		select {
		case <-ticker.C:
			sendStart := time.Now()

			msg := WebSocketMessage{
				Type:       "message",
				ToUserID:   int64((clientID % config.Connections) + 1), // 随机发给其他用户
				Ciphertext: fmt.Sprintf("test_message_%d_%d", clientID, time.Now().UnixNano()),
				MessageKey: fmt.Sprintf("key_%d_%d", clientID, time.Now().UnixNano()),
				Timestamp:  time.Now().UnixMilli(),
			}

			data, _ := json.Marshal(msg)
			err := conn.WriteMessage(websocket.TextMessage, data)
			if err != nil {
				atomic.AddInt64(&stats.Errors, 1)
				return
			}

			atomic.AddInt64(&stats.MessagesSent, 1)

			// 记录延迟
			latency := time.Since(sendStart).Milliseconds()
			atomic.AddInt64(&stats.TotalLatency, latency)

			// 更新最小/最大延迟
			updateMinMaxLatency(latency)

		case <-done:
			return
		}
	}
}

// readMessages 读取消息
func readMessages(conn *websocket.Conn, done chan struct{}) {
	defer close(done)

	for {
		_, _, err := conn.ReadMessage()
		if err != nil {
			return
		}
		atomic.AddInt64(&stats.MessagesReceived, 1)
	}
}

// updateMinMaxLatency 更新最小/最大延迟
func updateMinMaxLatency(latency int64) {
	for {
		min := atomic.LoadInt64(&stats.MinLatency)
		if min == 0 || latency < min {
			if atomic.CompareAndSwapInt64(&stats.MinLatency, min, latency) {
				break
			}
		} else {
			break
		}
	}

	for {
		max := atomic.LoadInt64(&stats.MaxLatency)
		if latency > max {
			if atomic.CompareAndSwapInt64(&stats.MaxLatency, max, latency) {
				break
			}
		} else {
			break
		}
	}
}

// printStats 定期输出统计
func printStats(startTime time.Time, duration time.Duration) {
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()

	endTime := startTime.Add(duration)

	for time.Now().Before(endTime) {
		<-ticker.C

		totalConn := atomic.LoadInt64(&stats.TotalConnections)
		successConn := atomic.LoadInt64(&stats.SuccessConnections)
		failedConn := atomic.LoadInt64(&stats.FailedConnections)
		sent := atomic.LoadInt64(&stats.MessagesSent)
		received := atomic.LoadInt64(&stats.MessagesReceived)
		totalLatency := atomic.LoadInt64(&stats.TotalLatency)
		errors := atomic.LoadInt64(&stats.Errors)

		elapsed := time.Since(startTime).Seconds()
		avgLatency := int64(0)
		if sent > 0 {
			avgLatency = totalLatency / sent
		}

		log.Printf("[统计] 时间: %.0fs | 连接: %d (成功: %d, 失败: %d) | 消息: 发送=%d, 接收=%d | 延迟: 平均=%dms | 错误: %d",
			elapsed, totalConn, successConn, failedConn, sent, received, avgLatency, errors)
	}
}

// printFinalStats 输出最终统计
func printFinalStats(duration time.Duration) {
	totalConn := atomic.LoadInt64(&stats.TotalConnections)
	successConn := atomic.LoadInt64(&stats.SuccessConnections)
	failedConn := atomic.LoadInt64(&stats.FailedConnections)
	sent := atomic.LoadInt64(&stats.MessagesSent)
	received := atomic.LoadInt64(&stats.MessagesReceived)
	totalLatency := atomic.LoadInt64(&stats.TotalLatency)
	minLatency := atomic.LoadInt64(&stats.MinLatency)
	maxLatency := atomic.LoadInt64(&stats.MaxLatency)
	errors := atomic.LoadInt64(&stats.Errors)

	avgLatency := int64(0)
	if sent > 0 {
		avgLatency = totalLatency / sent
	}

	seconds := duration.Seconds()
	msgPerSec := float64(sent) / seconds

	log.Printf("\n===========================================")
	log.Printf("测试完成！")
	log.Printf("===========================================")
	log.Printf("测试时长: %.2fs", seconds)
	log.Printf("-------------------------------------------")
	log.Printf("连接统计:")
	log.Printf("  总连接数: %d", totalConn)
	log.Printf("  成功连接: %d (%.2f%%)", successConn, float64(successConn)/float64(totalConn)*100)
	log.Printf("  失败连接: %d (%.2f%%)", failedConn, float64(failedConn)/float64(totalConn)*100)
	log.Printf("-------------------------------------------")
	log.Printf("消息统计:")
	log.Printf("  发送消息: %d (%.0f msg/s)", sent, msgPerSec)
	log.Printf("  接收消息: %d", received)
	log.Printf("  接收率: %.2f%%", float64(received)/float64(sent)*100)
	log.Printf("-------------------------------------------")
	log.Printf("延迟统计:")
	log.Printf("  平均延迟: %d ms", avgLatency)
	log.Printf("  最小延迟: %d ms", minLatency)
	log.Printf("  最大延迟: %d ms", maxLatency)
	log.Printf("-------------------------------------------")
	log.Printf("错误统计:")
	log.Printf("  总错误数: %d", errors)
	log.Printf("===========================================")

	// 性能评估
	if successConn >= totalConn*95/100 && msgPerSec >= 10000 {
		log.Printf("✅ 测试通过！支持 10000+ 消息/秒并发")
	} else if msgPerSec >= 5000 {
		log.Printf("⚠️  性能一般：%.0f msg/s (目标: 10000+ msg/s)", msgPerSec)
	} else {
		log.Printf("❌ 性能不足：%.0f msg/s (目标: 10000+ msg/s)", msgPerSec)
	}
}
