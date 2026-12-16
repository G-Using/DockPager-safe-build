#pragma once

#import <Preferences/PSListController.h>

// 越狱源地址只在这里定义一次，面板脚注与打开按钮共用。
// 结尾的斜杠不能省：GitHub Pages 对 /repo 会回 301 跳到 /repo/，
// Sileo 不跟随重定向，拿到 301 就直接报「无效 URL」。
static NSString * const GUsingDockPagerRepositoryURL = @"https://g-using.github.io/repo/";

@interface GUsingDockPagerRootListController : PSListController
@end
