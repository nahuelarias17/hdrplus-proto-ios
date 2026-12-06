#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Ejecuta el bloque y convierte una NSException de Objective-C (que AVFoundation
/// lanza ante ajustes inválidos y cerraría la app) en un NSError.
BOOL HPTryObjC(NS_NOESCAPE void (^block)(void), NSError * _Nullable * _Nullable error);

NS_ASSUME_NONNULL_END
