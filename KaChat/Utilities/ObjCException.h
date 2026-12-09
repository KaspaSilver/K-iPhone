#pragma once

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`, returning the Objective-C exception it raised, or nil. Swift can't catch these, and Core Data
/// raises one (instead of returning an error) when its database can't be opened, which ends the app.
NSException * _Nullable KCatchObjCException(NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
