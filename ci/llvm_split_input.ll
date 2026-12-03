define internal i32 @add(i32 %a, i32 %b) { %r = add i32 %a, %b
 ret i32 %r }
define i32 @sum(ptr %xs, i32 %n) {
entry: br label %loop
loop: %i = phi i32 [0, %entry], [%i1, %loop]
 %t = phi i32 [0, %entry], [%t1, %loop]
 %p = getelementptr i32, ptr %xs, i32 %i
 %x = load i32, ptr %p
 %t1 = call i32 @add(i32 %t, i32 %x)
 %i1 = add i32 %i, 1
 %c = icmp slt i32 %i1, %n
 br i1 %c, label %loop, label %done
done: ret i32 %t1 }
define i32 @other(i32 %a) { %r = call i32 @add(i32 %a, i32 1)
 ret i32 %r }
define i32 @main() { %r = call i32 @other(i32 41)
 ret i32 %r }
