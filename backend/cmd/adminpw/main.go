// Copyright (C) 2026 dmmgogogo
// SPDX-License-Identifier: AGPL-3.0-only

// adminpw 生成管理后台的密码哈希：在终端里无回显地输入两遍密码，输出要填进 [admin] password_hash 的哈希。
// 密码不会显示、不写文件，也不接受命令行参数和管道（会留在命令历史里）。
package main

import (
	"errors"
	"fmt"
	"os"
	"unicode/utf8"

	"secure-chat/utils"

	"golang.org/x/crypto/bcrypt"
	"golang.org/x/term"
)

const minLen = 12

func main() {
	hash, err := run()
	if err != nil {
		fmt.Fprintln(os.Stderr, "出错：", err)
		os.Exit(1)
	}
	fmt.Println(hash)
}

func run() (string, error) {
	if len(os.Args) > 1 {
		return "", errors.New("不接受参数，直接运行后按提示输入密码")
	}
	fd := int(os.Stdin.Fd())
	if !term.IsTerminal(fd) {
		return "", errors.New("要在终端里运行，不能用管道输入")
	}
	read := func(prompt string) (string, error) {
		fmt.Fprint(os.Stderr, prompt)
		b, err := term.ReadPassword(fd)
		fmt.Fprintln(os.Stderr)
		return string(b), err
	}
	password, err := read("管理员密码（至少 12 位）：")
	if err != nil {
		return "", err
	}
	if utf8.RuneCountInString(password) < minLen {
		return "", fmt.Errorf("密码不能少于 %d 位", minLen)
	}
	if err := utils.ValidatePassword(password, ""); err != nil {
		return "", err
	}
	again, err := read("再输入一遍：")
	if err != nil {
		return "", err
	}
	if password != again {
		return "", errors.New("两次输入不一样")
	}
	// 比普通用户的强度高：登录次数很少，慢一点没关系
	hash, err := bcrypt.GenerateFromPassword([]byte(password), 12)
	return string(hash), err
}
