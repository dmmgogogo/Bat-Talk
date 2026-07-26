package utils

import (
	"errors"
	"regexp"
	"strings"

	"golang.org/x/crypto/bcrypt"
)

const (
	// PasswordMinLen 密码最小长度（字符数）
	PasswordMinLen = 8
	// PasswordMaxLen 密码最大长度（字符数）
	PasswordMaxLen = 64
	// PasswordMaxBytes bcrypt 硬上限：超过 72 字节的部分会被静默截断，
	// 必须显式拒绝，否则中文密码会出现"后半截不生效"。
	PasswordMaxBytes = 72
)

var (
	ErrPasswordTooShort      = errors.New("密码长度不能少于 8 位")
	ErrPasswordTooLong       = errors.New("密码长度不能超过 64 位")
	ErrPasswordTooManyBytes  = errors.New("密码过长，请减少字符数（含中文时上限更低）")
	ErrPasswordAllDigits     = errors.New("密码不能是纯数字")
	ErrPasswordContainsPhone = errors.New("密码不能包含手机号")
)

var digitsOnlyPattern = regexp.MustCompile(`^\d+$`)

// ValidatePassword 校验密码强度。
// phone 传归一化后的手机号（形如 +8613800138000），为空则跳过手机号检查。
func ValidatePassword(password, phone string) error {
	runeLen := len([]rune(password))
	if runeLen < PasswordMinLen {
		return ErrPasswordTooShort
	}
	if runeLen > PasswordMaxLen {
		return ErrPasswordTooLong
	}
	if len(password) > PasswordMaxBytes {
		return ErrPasswordTooManyBytes
	}
	if digitsOnlyPattern.MatchString(password) {
		return ErrPasswordAllDigits
	}
	if phone != "" {
		// phone 带国家码（+8613800138000），而用户常只把本机号段（13800138000）写进密码，
		// 因此对完整号码及其各级后缀逐个做包含检查；后缀短于 6 位无区分度，不再检查
		digits := strings.TrimPrefix(phone, "+")
		for i := 0; i+6 <= len(digits); i++ {
			if strings.Contains(password, digits[i:]) {
				return ErrPasswordContainsPhone
			}
		}
	}
	return nil
}

// HashPassword 生成 bcrypt hash（cost 固定为 DefaultCost=10，与管理员改库时保持一致）
func HashPassword(password string) (string, error) {
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return "", err
	}
	return string(hash), nil
}

// VerifyPassword 校验密码是否匹配 hash。hash 为空或密码不匹配均返回 false。
func VerifyPassword(hash, password string) bool {
	if hash == "" {
		return false
	}
	return bcrypt.CompareHashAndPassword([]byte(hash), []byte(password)) == nil
}
