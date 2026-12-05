import { Transform } from 'class-transformer';
import { IsEmail } from 'class-validator';

export class AddMemberDto {
  @Transform(({ value }) => (typeof value === 'string' ? value.trim().toLowerCase() : value))
  @IsEmail({}, { message: 'Email không hợp lệ' })
  email: string;
}
