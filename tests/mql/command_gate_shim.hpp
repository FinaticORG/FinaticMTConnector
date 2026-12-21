// Native MQL4/MQL5 API shim for running real EA command-gate functions as C++.
#pragma once
#include <string>
#include <vector>
#include <iostream>
#include <cstdio>
#include <cstdlib>
#include <cmath>
using string = std::string;
using datetime = long;
using ushort = unsigned short;
using uint = unsigned int;
using ulong = unsigned long;
inline int StringLen(string s) { return (int)s.size(); }
inline int StringFind(string s, string sub, int from = 0) { auto n = s.find(sub, from); return n == s.npos ? -1 : (int)n; }
inline string StringSubstr(string s, int start, int count = -1) { return s.substr(start, count < 0 ? s.npos : count); }
inline int StringGetCharacter(string s, int at) { return (unsigned char)s.at(at); }
inline void StringTrimLeft(string &s) { size_t p = s.find_first_not_of(" \t\r\n"); s = p == s.npos ? "" : s.substr(p); }
inline string IntegerToString(long n) { return std::to_string(n); }
inline string DoubleToString(double n, int digits) { char b[64]; snprintf(b, sizeof(b), "%.*f", digits, n); return b; }
inline double StringToDouble(string s) { return atof(s.c_str()); }
inline long StringToInteger(string s) { return atol(s.c_str()); }
inline int StringReplace(string &s, string from, string to) { size_t p = 0; int n = 0; while ((p = s.find(from, p)) != s.npos) { s.replace(p, from.size(), to); p += to.size(); n++; } return n; }
inline string ShortToString(ushort c) { return string(1, (char)c); }
template<class... T> string StringFormat(const char *f, T... a) { char b[256]; snprintf(b, sizeof(b), f, a...); return b; }
inline int StringToLower(string &s) { for (auto &c : s) c = (char)tolower(c); return 1; }
template<class... T> void Print(T... args) {}
long g_nowGmt = 1000000;         // seconds
long g_accountLogin = 4242;
inline long TimeGMT() { return g_nowGmt; }
inline long TimeCurrent() { return g_nowGmt; }
inline long AccountNumber() { return g_accountLogin; }
#define ACCOUNT_LOGIN 0
inline long AccountInfoInteger(int) { return g_accountLogin; }
inline unsigned long GetTickCount() { return 0; }
#ifndef SYMBOL_FILLING_FOK
#define SYMBOL_FILLING_FOK 1
#define SYMBOL_FILLING_IOC 2
#endif
