#ifndef Archive_h
#define Archive_h

#import <Foundation/Foundation.h>

// Both return nil on success, or an error message.
NSString * _Nullable createZip(NSString * _Nonnull sourcePath, NSString * _Nonnull zipPath);

NSString * _Nullable extractArchive(NSString * _Nonnull archivePath, NSString * _Nonnull destinationPath);

// mapper returns where to write each entry, or nil to skip it.
NSString * _Nullable extractArchiveMapped(NSString * _Nonnull archivePath, NSString * _Nullable (^ _Nonnull mapper)(NSString * _Nonnull name));

// Reads one small member (a leading ./ is ignored); nil if missing or larger than maxSize.
NSData * _Nullable readArchiveMember(NSString * _Nonnull archivePath, NSString * _Nonnull memberName, NSUInteger maxSize);

NSArray<NSString *> * _Nonnull archiveMemberNames(NSString * _Nonnull archivePath);

#endif /* Archive_h */
